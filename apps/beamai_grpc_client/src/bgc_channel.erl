-module(bgc_channel).
-moduledoc """
channel 进程（designs/grpc-client.md §2、§3）：名字解析、每个地址一个 subchannel、负载均衡策略
（`bgc_lb`）、选择器、排队等连接的调用、空闲超时。

**选择器**放在 `persistent_term`（`{bgc_channel, Name}`）：`#{channel, state, picker, config}`。
`picker` 是 `{Entries, Atomics}`，Entries 是可选 subchannel 的 `{GunPid, SubPid, Counter}` 元组；
调用方直接读它，多个时用 `atomics` 计数轮询，不经过 channel 进程。只有没有可用连接时才
`gen_server:call` 进来排队。选择器只在状态变化时重写，频率很低。

**名字解析**：第一次有调用时才解析（channel 起来时是 `idle`）。解析在单独的进程里做（dns 可能
阻塞）。重新解析：用着的连接断了、或者对外状态变成 `transient_failure` 时，受 `min_resolve_interval`
（缺省 30 s）限制；另外每 `resolve_interval`（缺省 30 min）定期刷新。静态地址不重新解析。
解析失败且还没有地址时对外 `transient_failure`，按退避重试。

**排队**：没有可用连接时：
- `wait_for_ready = false`（缺省）：`transient_failure` 立刻以 `unavailable` 失败；`idle` /
  `connecting` 排队，变成 `transient_failure` 时以 `unavailable` 失败；
- `wait_for_ready = true`：一直排队，直到有可用连接或 deadline。

**空闲**：`idle_timeout`（缺省 30 min，`infinity` 关闭）内没有调用（进行中的调用数为 0 且没有
新调用），断开所有连接回 `idle`；下一次调用重新连。调用数由调用方在 `counters` 里增减。

**channelz**（designs/channelz.md）：起来时登记 channel（`bg_channelz`），id 经 subchannel 的选项
`channelz_parent` 传下去；对外状态变化记 trace；调用计数（`calls`）由 `bgc_call` 增减。
""".
-behaviour(gen_server).

-export([start_link/4, pick/3, pick/4, state/1, lookup/1, config/1, call_config/1]).
-export([schedule/1, target_name/3]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-type address() :: bgc_resolver:address().
-type state() :: idle | connecting | ready | transient_failure | shutdown.
-type entry() :: {pid(), pid(), counters:counters_ref()}.
-export_type([address/0, state/0, entry/0]).

-define(KEY(Name), {bgc_channel, Name}).

-spec start_link(term(), {module(), term()}, map(), pid()) -> gen_server:start_ret().
start_link(Name, Target, Opts, Parent) -> gen_server:start_link(?MODULE, {Name, Target, Opts, Parent}, []).

-doc "选择器（没有这个 channel 时 `error`）。".
-spec lookup(term()) -> {ok, map()} | error.
lookup(Name) ->
    case persistent_term:get(?KEY(Name), undefined) of
        undefined -> error;
        P -> {ok, P}
    end.

-doc "channel 的调用配置（压缩、上限、拦截器、service config 等）。".
-spec config(term()) -> {ok, map()} | error.
config(Name) ->
    case lookup(Name) of
        {ok, #{config := C}} -> {ok, C};
        error -> error
    end.

-spec state(term()) -> state().
state(Name) ->
    case lookup(Name) of
        {ok, #{state := S}} -> S;
        error -> shutdown
    end.

-doc "取一个可用的连接。没有时排队，最多等到 Deadline（单调毫秒或 `infinity`）。".
-spec pick(term(), beamai_grpc:deadline(), boolean()) -> {ok, entry()} | {error, beamai_grpc:grpc_error()}.
pick(Name, Deadline, WaitForReady) -> pick(Name, Deadline, WaitForReady, undefined).

-doc """
同 `pick/3`；Exclude 是刚看到在关（GOAWAY）的 gun 连接：选择器还没更新、又选到它时，改走
channel 进程（subchannel 已同步通知过 channel，channel 处理到这个请求时选择器已更新）。
""".
-spec pick(term(), beamai_grpc:deadline(), boolean(), pid() | undefined) ->
    {ok, entry()} | {error, beamai_grpc:grpc_error()}.
pick(Name, Deadline, WaitForReady, Exclude) ->
    case lookup(Name) of
        {ok, #{state := ready, picker := P} = Pt} when tuple_size(element(1, P)) > 0 ->
            case choose(P) of
                {Exclude, _, _} -> call_pick(Pt, Deadline, WaitForReady);
                E -> {ok, E}
            end;
        {ok, Pt} -> call_pick(Pt, Deadline, WaitForReady);
        error ->
            unavailable(<<"no such channel">>)
    end.

call_pick(Pt, Deadline, WaitForReady) ->
    case Pt of
        #{channel := Ch} ->
            Timeout = bg_timeout:remaining(Deadline),
            try gen_server:call(Ch, {pick, WaitForReady, Deadline}, Timeout)
            catch
                exit:{timeout, _} -> {error, #{status => deadline_exceeded,
                                               message => <<"deadline exceeded while waiting for a connection">>}};
                exit:_ -> unavailable(<<"channel is shutting down">>)
            end
    end.

choose({Es, A, Sched}) -> element(element(atomics:add_get(A, 1, 1) rem tuple_size(Sched) + 1, Sched), Es);
choose({{E}, _}) -> E;
choose({Es, A}) -> element(atomics:add_get(A, 1, 1) rem tuple_size(Es) + 1, Es).

-doc "由 channel 选项算出调用时用的配置（`start_channel` 先用它校验选项）。".
-spec call_config(map()) -> {ok, map()} | {error, term()}.
call_config(Opts) ->
    case service_config(Opts) of
        {ok, SC} ->
            UA = case maps:get(user_agent_prefix, Opts, undefined) of
                     undefined -> beamai_grpc:user_agent();
                     P -> iolist_to_binary([P, " ", beamai_grpc:user_agent()])
                 end,
            Throttle = throttle(maps:get(throttling, SC), undefined),
            BinLog = case maps:find(binary_log, Opts) of
                         error -> {ok, undefined};
                         {ok, BLOpt} -> bg_binlog:compile(BLOpt)
                     end,
            call_config(Opts, SC, UA, Throttle, BinLog);
        {error, R} ->
            {error, {bad_service_config, R}}
    end.

call_config(Opts, _SC, _UA, _Throttle, {error, _}) ->
    {error, {bad_option, binary_log, maps:get(binary_log, Opts)}};
call_config(Opts, SC, UA, Throttle, {ok, BinLog}) ->
            {ok, #{compression => maps:get(compression, Opts, identity),
                   max_recv => maps:get(max_recv_message_size, Opts, bg_frame:default_max_recv()),
                   max_send => maps:get(max_send_message_size, Opts, infinity),
                   unary_interceptors => maps:get(unary_interceptors, Opts, []),
                   stream_interceptors => maps:get(stream_interceptors, Opts, []),
                   codecs => maps:get(codecs, Opts, []),
                   user_agent => UA,
                   recv_window => maps:get(recv_window, Opts, 1048576),
                   send_buffer => maps:get(send_buffer, Opts, 1048576),
                   retry_buffer => maps:get(retry_buffer_size, Opts, 262144),
                   service_config => SC,
                   throttle => Throttle,
                   binary_log => BinLog,
                   calls => bg_channelz:call_counters(),
                   activity => counters:new(2, [write_concurrency])}}.

service_config(#{service_config := SC}) -> bgc_service_config:parse(SC);
service_config(_) -> {ok, bgc_service_config:empty()}.

%% 参数没变时沿用原来的令牌桶（换 service config 不重置令牌）
throttle(undefined, _Old) -> undefined;
throttle(T, #{tokens := _} = Old) when map_size(T) + 1 =:= map_size(Old) ->
    case maps:without([tokens], Old) =:= T of
        true -> Old;
        false -> throttle(T, undefined)
    end;
throttle(#{max_tokens := Max} = T, _Old) ->
    A = atomics:new(1, [{signed, true}]),
    atomics:put(A, 1, Max * 1000),
    T#{tokens => A}.

%%--------------------------------------------------------------------

init({Name, {Mod, Target}, Opts, Parent}) ->
    process_flag(trap_exit, true),
    {ok, Cfg} = call_config(Opts),
    {LbMod, LbCfg} = lb_policy(maps:get(service_config, Cfg), Opts),
    S = #{name => Name, resolver => Mod, target => Target, opts => Opts, parent => Parent, sup => undefined,
          addrs => undefined, resolving => undefined, resolve_error => undefined, last_resolve => undefined,
          resolve_timer => undefined, resolve_backoff => bgc_backoff:new(maps:get(backoff, Opts, #{})),
          subs => [], sub_state => #{}, sub_info => #{},
          lb => LbMod, lb_cfg => LbCfg, lb_st => LbMod:init(LbCfg),
          default_sc => maps:get(service_config, Cfg),
          state => idle, waiters => #{}, last_error => undefined, config => Cfg,
          picker => {{}, atomics:new(1, [])},
          idle_timeout => maps:get(idle_timeout, Opts, 1800000), idle_seen => {0, now_ms()}},
    Calls = maps:get(calls, Cfg),
    Self = self(),
    TargetName = target_name(maps:get('$target', Opts, undefined), Mod, Target),
    CzId = bg_channelz:register(channel, 0, io_lib:format("~0tp", [Name]),
                                fun() -> (bg_channelz:call_data(Calls))#{state => bg_channelz:state(state(Name)),
                                                                          target => TargetName} end,
                                Self),
    bg_channelz:trace(CzId, info, "Channel created"),
    publish(S#{cz_id => CzId}),
    {ok, S#{cz_id => CzId}, {continue, start}}.

-doc false.
%% channelz 的 ChannelData.target：用户给的 target 写成字符串（"dns:///h:443"、"h:p"、"h1:p1,h2:p2"）
target_name(T, _Mod, _Parsed) when is_binary(T) -> T;
target_name([C | _] = T, Mod, Parsed) when is_integer(C) ->
    case unicode:characters_to_binary(T) of
        B when is_binary(B) -> B;
        _ -> target_name(undefined, Mod, Parsed)
    end;
target_name({_, P} = HP, Mod, Parsed) when is_integer(P) ->
    case host_port(HP) of
        error -> target_name(undefined, Mod, Parsed);
        B -> B
    end;
target_name([_ | _] = L, Mod, Parsed) ->
    case lists:member(error, [host_port(HP) || HP <- L]) of
        true -> target_name(undefined, Mod, Parsed);
        false -> iolist_to_binary(lists:join(",", [host_port(HP) || HP <- L]))
    end;
target_name(_, Mod, Parsed) ->
    unicode:characters_to_binary(io_lib:format("~0tp", [{Mod, Parsed}])).

host_port({H, P}) when is_integer(P) ->
    Host = if tuple_size(H) =:= 8 -> ["[", inet:ntoa(H), "]"];
              is_tuple(H) -> inet:ntoa(H);
              true -> H
           end,
    try iolist_to_binary([Host, ":", integer_to_binary(P)]) catch _:_ -> error end;
host_port(_) -> error.


lb_policy(#{lb := {Policy, Cfg}}, _Opts) -> {bgc_lb:module(Policy), Cfg};
lb_policy(_, Opts) -> {bgc_lb:module(maps:get(lb_policy, Opts, pick_first)), #{shuffle => false}}.

%%--------------------------------------------------------------------
%% ORCA（designs/orca.md）：策略的可选回调

lb_orca(#{lb := Lb, lb_st := LbSt}) ->
    _ = code:ensure_loaded(Lb),
    case erlang:function_exported(Lb, orca, 1) of
        true -> Lb:orca(LbSt);
        false -> none
    end.

%% 把策略要的 OOB 设置告诉每个 subchannel（没变时 subchannel 自己忽略）
oob_sync(#{subs := Subs} = S) ->
    Want = case lb_orca(S) of
               {oob, Ms} -> Ms;
               _ -> off
           end,
    [bgc_subchannel:oob(P, Want) || {_, P} <- Subs],
    S.

%% 策略要周期重算选择器（权重）时起定时器
%% 每次换策略 / 配置都换一个标记，旧的定时器到了也不再续（不会叠出多条定时链）
schedule_lb_tick(#{lb := Lb, lb_st := LbSt} = S) ->
    _ = code:ensure_loaded(Lb),
    case erlang:function_exported(Lb, update_period, 1) of
        true ->
            Tag = make_ref(),
            _ = erlang:send_after(Lb:update_period(LbSt), self(), {lb_tick, Tag}),
            S#{lb_tick => Tag};
        false ->
            S#{lb_tick => undefined}
    end.

-doc false.
%% 按权重的调度表（gRFC A58 的 EDF）：一轮里每个下标出现的次数与权重成正比，调用方用原子计数在表里轮转。
%% 非零权重不到两个时不用（普通轮询）；权重为 0 的按非零权重的平均值算。
schedule(Weights) ->
    NonZero = [W || W <- Weights, W > 0],
    case length(NonZero) >= 2 of
        false -> undefined;
        true ->
            Mean = lists:sum(NonZero) / length(NonZero),
            Ws = [case W > 0 of true -> W; false -> Mean end || W <- Weights],
            Max = lists:max(Ws),
            Scaled = [max(1, round(W / Max * 100)) || W <- Ws],
            %% 初始 deadline 错开（避免同权重的成片），但取确定值：权重不变时调度表不变，
            %% publish 写进 persistent_term 的值相同就不会真的替换（替换会触发全局扫描）
            N = length(Scaled),
            Q0 = gb_sets:from_list([{(I / (N + 1)) / S, I, 1 / S} || {I, S} <- lists:zip(lists:seq(1, N), Scaled)]),
            list_to_tuple(edf(lists:sum(Scaled), Q0, []))
    end.

edf(0, _Q, Acc) -> lists:reverse(Acc);
edf(N, Q0, Acc) ->
    {{D, I, P}, Q} = gb_sets:take_smallest(Q0),
    edf(N - 1, gb_sets:add({D + P, I, P}, Q), [I | Acc]).

handle_continue(start, #{parent := Parent} = S) ->
    {subchannels, Sup, _, _} = lists:keyfind(subchannels, 1, supervisor:which_children(Parent)),
    schedule_idle_check(S),
    {noreply, schedule_lb_tick(S#{sup := Sup})}.

handle_call({pick, _WFR, _Deadline}, _From, #{state := ready, picker := P} = S) when tuple_size(element(1, P)) > 0 ->
    {reply, {ok, choose(P)}, S};
handle_call({pick, false, _Deadline}, _From, #{state := transient_failure} = S) ->
    {reply, tf_error(S), S};
handle_call({pick, WFR, Deadline}, {Pid, _} = From, S) ->
    Tag = make_ref(),
    TRef = case Deadline of
               infinity -> undefined;
               _ -> erlang:send_after(bg_timeout:remaining(Deadline), self(), {waiter_expired, Tag})
           end,
    W = #{from => From, wfr => WFR, mref => monitor(process, Pid), tref => TRef},
    S1 = S#{waiters := maps:put(Tag, W, maps:get(waiters, S))},
    {noreply, case S of
                  #{state := idle} -> exit_idle(S1);
                  _ -> S1
              end};
handle_call(_Req, _From, S) ->
    {reply, {error, badreq}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({bgc_subchannel, Pid, St, Info}, #{sub_state := SS, lb := Lb, lb_st := LbSt} = S0) ->
    case SS of
        #{Pid := Old} ->
            SI = case St of
                     ready -> maps:put(Pid, Info, maps:get(sub_info, S0));
                     _ -> maps:remove(Pid, maps:get(sub_info, S0))
                 end,
            S1 = S0#{sub_state := SS#{Pid := St}, sub_info := SI,
                     last_error := case St of
                                       transient_failure -> Info;
                                       _ -> maps:get(last_error, S0)
                                   end},
            {Actions, LbSt1} = Lb:sub_state(Pid, St, subs(S1), LbSt),
            S2 = act(Actions, S1#{lb_st := LbSt1}),
            %% 用着的连接断了：重新解析一次（受最小间隔限制）
            S3 = case Old =:= ready andalso St =/= ready of
                     true -> resolve_now(S2);
                     false -> S2
                 end,
            {noreply, refresh(S3)};
        _ ->
            {noreply, S0}
    end;
handle_info({resolved, Ref, Result}, #{resolving := {_, Ref}} = S) ->
    {noreply, refresh(on_resolved(Result, S#{resolving := undefined, last_resolve := now_ms()}))};
handle_info({'EXIT', Pid, _}, #{resolving := {Pid, _}} = S) ->
    {noreply, S};
handle_info(resolve, S) ->
    {noreply, refresh(start_resolve(S#{resolve_timer := undefined}))};
handle_info({lb_tick, Tag}, #{lb_tick := Tag} = S) ->
    {noreply, refresh(schedule_lb_tick(S))};
handle_info({lb_tick, _}, S) ->
    {noreply, S};
handle_info(idle_check, S) ->
    schedule_idle_check(S),
    {noreply, idle_check(S)};
handle_info({waiter_expired, Tag}, #{waiters := Ws} = S) ->
    case maps:take(Tag, Ws) of
        {#{mref := M}, Ws1} -> demonitor(M, [flush]), {noreply, S#{waiters := Ws1}};
        error -> {noreply, S}
    end;
handle_info({'DOWN', M, process, _, _}, #{waiters := Ws} = S) ->
    {noreply, S#{waiters := maps:filter(fun(_, #{mref := M1}) -> M1 =/= M end, Ws)}};
handle_info({'EXIT', Pid, _}, #{subs := Subs} = S) ->
    %% subchannel 崩了：同一地址重建一个
    case lists:keyfind(Pid, 2, Subs) of
        {Addr, Pid} ->
            {_, New} = start_sub(Addr, S),
            S1 = S#{subs := lists:keyreplace(Pid, 2, Subs, {Addr, New}),
                    sub_state := maps:put(New, idle, maps:remove(Pid, maps:get(sub_state, S))),
                    sub_info := maps:remove(Pid, maps:get(sub_info, S))},
            {noreply, refresh(lb_update(S1))};
        false ->
            {noreply, S}
    end;
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, #{name := Name} = S) ->
    reply_all(unavailable(<<"channel stopped">>), S),
    _ = persistent_term:erase(?KEY(Name)),
    ok.

%%--------------------------------------------------------------------
%% 名字解析

exit_idle(#{addrs := undefined, resolving := undefined} = S) ->
    refresh(start_resolve(S));
exit_idle(#{addrs := undefined} = S) ->
    S;
exit_idle(#{lb := Lb, lb_st := LbSt} = S) ->
    {Actions, LbSt1} = Lb:exit_idle(subs(S), LbSt),
    refresh(act(Actions, S#{lb_st := LbSt1})).

start_resolve(#{resolving := {_, _}} = S) -> S;
start_resolve(#{resolver := Mod, target := T, opts := Opts} = S) ->
    Self = self(),
    Ref = make_ref(),
    Pid = spawn_link(fun() -> Self ! {resolved, Ref, bgc_resolver:resolve(Mod, T, Opts)} end),
    S#{resolving := {Pid, Ref}}.

on_resolved({ok, Addrs, Extra}, S0) ->
    S = apply_service_config(Extra, S0#{resolve_error := undefined,
                                        resolve_backoff := bgc_backoff:reset(maps:get(resolve_backoff, S0))}),
    Wanted = maps:size(maps:get(waiters, S)) > 0 orelse maps:get(state, S) =/= idle,
    S1 = lb_update(set_addresses(Addrs, S)),
    S2 = schedule_refresh(S1),
    case Wanted andalso (maps:get(lb, S2)):state(subs(S2), maps:get(lb_st, S2)) =:= idle of
        true -> exit_idle(S2);
        false -> S2
    end;
on_resolved({error, R}, #{addrs := undefined, resolve_backoff := B0} = S) ->
    %% 还没有地址：transient_failure，按退避重试
    {_, At, B} = bgc_backoff:attempt(now_ms(), B0),
    T = erlang:send_after(max(0, At - now_ms()), self(), resolve),
    S#{resolve_error := R, last_error := {resolve, R}, resolve_backoff := B, resolve_timer := T};
on_resolved({error, _R}, S) ->
    %% 已有地址：沿用旧的
    schedule_refresh(S).

%% 解析器给的 service config（gRFC A2）：合法的用它；`none` 退回缺省配置（`service_config` 选项）；
%% 不合法的沿用当前配置。换了负载均衡策略时重建 LB 状态，随后的 lb_update 按现有 subchannel 重来。
apply_service_config(#{service_config := {ok, SC}}, S) -> switch_service_config(SC, S);
apply_service_config(#{service_config := none}, #{default_sc := SC} = S) -> switch_service_config(SC, S);
apply_service_config(#{service_config := {error, R}}, #{name := Name} = S) ->
    logger:warning("beamai_grpc_client: channel ~0p ignores invalid service config from resolver: ~0p", [Name, R]),
    S;
apply_service_config(_, S) -> S.

switch_service_config(SC, #{config := #{service_config := SC}} = S) -> S;
switch_service_config(SC, #{config := Cfg, opts := Opts, lb := Lb, lb_cfg := LbCfg} = S) ->
    Cfg1 = Cfg#{service_config := SC, throttle := throttle(maps:get(throttling, SC), maps:get(throttle, Cfg))},
    S1 = S#{config := Cfg1},
    case lb_policy(SC, Opts) of
        {Lb, LbCfg} -> publish(S1);
        {Lb1, LbCfg1} ->
            S2 = schedule_lb_tick(S1#{lb := Lb1, lb_cfg := LbCfg1, lb_st := Lb1:init(LbCfg1)}),
            publish(oob_sync(S2))
    end.

%% 重新解析（动态解析器才做），受最小间隔限制
resolve_now(#{resolver := Mod} = S) ->
    case Mod:dynamic() of
        false -> S;
        true ->
            Min = maps:get(min_resolve_interval, maps:get(opts, S), 30000),
            case S of
                #{resolving := {_, _}} -> S;
                #{last_resolve := Last} when is_integer(Last) ->
                    Wait = Last + Min - now_ms(),
                    case Wait > 0 of
                        true -> resolve_later(Wait, S);
                        false -> start_resolve(S)
                    end;
                _ -> start_resolve(S)
            end
    end.

schedule_refresh(#{resolver := Mod, opts := Opts} = S) ->
    case Mod:dynamic() of
        true -> resolve_later(maps:get(resolve_interval, Opts, 1800000), S);
        false -> S
    end.

%% 已排了更早的就不动（例如解析失败的退避比最小间隔短）
resolve_later(Ms, #{resolve_timer := Old} = S) ->
    case Old =/= undefined andalso erlang:read_timer(Old) of
        Left when is_integer(Left), Left =< Ms -> S;
        _ ->
            _ = Old =/= undefined andalso erlang:cancel_timer(Old),
            S#{resolve_timer := erlang:send_after(Ms, self(), resolve)}
    end.

%% 地址表变了：增删 subchannel（保留仍在的）
set_addresses(Addrs0, #{subs := Old} = S) ->
    Addrs = lists:uniq(Addrs0),
    Keep = [{A, P} || {A, P} <- Old, lists:member(A, Addrs)],
    [stop_sub(P, S) || {A, P} <- Old, not lists:member(A, Addrs)],
    New = [case lists:keyfind(A, 1, Keep) of
               {A, P} -> {A, P};
               false -> start_sub(A, S)
           end || A <- Addrs],
    Pids = [P || {_, P} <- New],
    S#{addrs := Addrs, subs := New,
       sub_state := maps:merge(maps:from_list([{P, idle} || P <- Pids]), maps:with(Pids, maps:get(sub_state, S))),
       sub_info := maps:with(Pids, maps:get(sub_info, S))}.

lb_update(#{lb := Lb, lb_st := LbSt} = S) ->
    {Actions, LbSt1} = Lb:update(subs(S), LbSt),
    oob_sync(act(Actions, S#{lb_st := LbSt1})).

start_sub(Addr, #{sup := Sup, opts := Opts} = S) ->
    {ok, Pid} = bgc_subchannel_sup:start_subchannel(Sup, self(), Addr,
                                                    Opts#{channelz_parent => maps:get(cz_id, S, 0)}),
    link(Pid),
    {Addr, Pid}.

stop_sub(Pid, #{sup := Sup}) ->
    unlink(Pid),
    _ = supervisor:terminate_child(Sup, Pid),
    ok.

subs(#{subs := Subs, sub_state := SS}) -> [{P, maps:get(P, SS)} || {_, P} <- Subs].

act(Actions, S) ->
    [case A of
         {connect, P} -> bgc_subchannel:connect(P);
         {disconnect, P} -> bgc_subchannel:disconnect(P)
     end || A <- Actions],
    S.

%%--------------------------------------------------------------------
%% 状态、选择器、排队

refresh(#{lb := Lb, lb_st := LbSt, state := Old} = S0) ->
    St = case S0 of
             #{addrs := undefined, resolving := {_, _}} -> connecting;
             #{addrs := undefined, resolve_error := E} when E =/= undefined -> transient_failure;
             #{addrs := undefined} -> idle;
             _ -> Lb:state(subs(S0), LbSt)
         end,
    S1 = set_picker(Lb:ready(subs(S0), LbSt), S0),
    S = set_state(St, S1),
    case St of
        ready -> reply_all_ready(S);
        transient_failure when Old =/= transient_failure -> resolve_now(fail_waiters(S));
        transient_failure -> fail_waiters(S);
        _ -> S
    end.

set_picker(Pids, #{sub_info := SI, picker := P0, lb := Lb, lb_st := LbSt} = S) ->
    A = element(2, P0),
    L = [{C, P, Cnt} || P <- Pids, {C, Cnt} <- [maps:get(P, SI, {undefined, undefined})], is_pid(C)],
    Entries = list_to_tuple(L),
    _ = code:ensure_loaded(Lb),
    Picker = case erlang:function_exported(Lb, weights, 2) andalso length(L) >= 2 of
                 true ->
                     case schedule(Lb:weights([{P, Cnt} || {_, P, Cnt} <- L], LbSt)) of
                         undefined -> {Entries, A};
                         Sched -> {Entries, A, Sched}
                     end;
                 false -> {Entries, A}
             end,
    S#{picker := Picker}.

reply_all_ready(#{picker := P, waiters := Ws} = S) when tuple_size(element(1, P)) > 0 ->
    [reply(W, {ok, choose(P)}) || W <- maps:values(Ws)],
    publish(S#{waiters := #{}});
reply_all_ready(S) ->
    publish(S).

fail_waiters(#{waiters := Ws} = S) ->
    E = tf_error(S),
    Keep = maps:filter(fun(_, #{wfr := true}) -> true;
                          (_, W) -> reply(W, E), false
                       end, Ws),
    S#{waiters := Keep}.

reply_all(Reply, #{waiters := Ws} = S) ->
    [reply(W, Reply) || W <- maps:values(Ws)],
    S#{waiters := #{}}.

reply(#{from := From, mref := M, tref := T}, Reply) ->
    demonitor(M, [flush]),
    _ = T =/= undefined andalso erlang:cancel_timer(T),
    gen_server:reply(From, Reply).

tf_error(#{last_error := R}) ->
    unavailable(iolist_to_binary(io_lib:format("failed to connect to all addresses; last error: ~0p", [R]))).

unavailable(Msg) -> {error, #{status => unavailable, message => Msg}}.

set_state(St, #{state := St} = S) ->
    publish(S);
set_state(St, #{state := Old, name := Name} = S0) ->
    S = publish(S0#{state := St}),
    bg_telemetry:event(bg_telemetry:client_connection() ++ [state_change], #{},
                       #{channel => Name, from => Old, to => St}),
    S.

publish(#{name := Name, state := St, picker := P, config := Cfg} = S) ->
    case persistent_term:get(?KEY(Name), undefined) of
        #{state := St} -> ok;
        _ -> bg_channelz:trace(maps:get(cz_id, S, 0), info, io_lib:format("Channel state change to ~ts",
                                                                          [string:uppercase(atom_to_list(St))]))
    end,
    persistent_term:put(?KEY(Name), #{channel => self(), state => St, picker => P, config => Cfg,
                                      orca => lb_orca(S)}),
    S.

%%--------------------------------------------------------------------
%% 空闲

schedule_idle_check(#{idle_timeout := infinity}) -> ok;
schedule_idle_check(#{idle_timeout := T}) ->
    erlang:send_after(max(10, T div 10), self(), idle_check),
    ok.

idle_check(#{idle_timeout := T, config := #{activity := A}, idle_seen := {Seen, Since}, state := St} = S) ->
    Active = counters:get(A, 1),
    Started = counters:get(A, 2),
    Now = now_ms(),
    if
        Active > 0; Started =/= Seen -> S#{idle_seen := {Started, Now}};
        St =:= idle -> S;
        Now - Since >= T -> enter_idle(S#{idle_seen := {Started, Now}});
        true -> S
    end.

enter_idle(#{lb := Lb, lb_cfg := Cfg, subs := Subs} = S) ->
    [bgc_subchannel:disconnect(P) || {_, P} <- Subs],
    {_, LbSt} = Lb:update(subs(S), Lb:init(Cfg)),
    S1 = S#{lb_st := LbSt, picker := {{}, element(2, maps:get(picker, S))}},
    set_state(idle, S1).

now_ms() -> erlang:monotonic_time(millisecond).
