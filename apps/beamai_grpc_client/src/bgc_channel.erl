-module(bgc_channel).
-moduledoc """
channel 进程（designs/grpc-client.md §2、§3）：管理各地址的 subchannel，聚合连接状态，维护
选择器，排队等连接的调用。M9 只有静态地址和 pick_first（gRFC A62 的子集）。

**选择器**放在 `persistent_term`（`{bgc_channel, Name}`）：`#{channel, state, conn, config}`。
调用方先直接读它，`ready` 时拿到 gun pid 就走，不经过 channel 进程；只有没连上时才
`gen_server:call` 进来排队。选择器只在状态变化时重写，频率很低。

**pick_first**：按地址顺序一个一个试（一次一个连接）；当前地址失败试下一个，一轮都失败进
`transient_failure`，之后各地址退避到期回 `idle` 时立刻再连，谁先连上用谁（A62 的"粘性
transient_failure"：期间对外一直报 `transient_failure`）。用着的连接断了，channel 回 `idle`，
下一次调用再从头试。

**排队**：没有可用连接时：
- `wait_for_ready = false`（缺省）：`transient_failure` 立刻以 `unavailable` 失败；`idle` /
  `connecting` 排队，连上就走，这一轮全失败时以 `unavailable` 失败；
- `wait_for_ready = true`：一直排队，直到连上或 deadline。
""".
-behaviour(gen_server).

-export([start_link/4, pick/3, state/1, lookup/1, config/1]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-type address() :: {inet:hostname() | inet:ip_address() | binary(), inet:port_number()}.
-type state() :: idle | connecting | ready | transient_failure | shutdown.
-export_type([address/0, state/0]).

-define(KEY(Name), {bgc_channel, Name}).

-spec start_link(term(), [address()], map(), pid()) -> gen_server:start_ret().
start_link(Name, Addrs, Opts, Parent) -> gen_server:start_link(?MODULE, {Name, Addrs, Opts, Parent}, []).

-doc "选择器（没有这个 channel 时 `error`）。".
-spec lookup(term()) -> {ok, map()} | error.
lookup(Name) ->
    case persistent_term:get(?KEY(Name), undefined) of
        undefined -> error;
        P -> {ok, P}
    end.

-doc "channel 的调用配置（压缩、上限、拦截器等）。".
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

-doc """
取一个可用的连接（gun pid）。没连上时排队，最多等到 Deadline（单调毫秒或 `infinity`）。
""".
-spec pick(term(), beamai_grpc:deadline(), boolean()) -> {ok, pid()} | {error, beamai_grpc:grpc_error()}.
pick(Name, Deadline, WaitForReady) ->
    case lookup(Name) of
        {ok, #{state := ready, conn := C}} when is_pid(C) -> {ok, C};
        {ok, #{channel := Ch}} ->
            Timeout = bg_timeout:remaining(Deadline),
            try gen_server:call(Ch, {pick, WaitForReady, Deadline}, Timeout)
            catch
                exit:{timeout, _} -> {error, #{status => deadline_exceeded,
                                               message => <<"deadline exceeded while waiting for a connection">>}};
                exit:_ -> unavailable(<<"channel is shutting down">>)
            end;
        error ->
            unavailable(<<"no such channel">>)
    end.

%%--------------------------------------------------------------------

init({Name, Addrs, Opts, Parent}) ->
    process_flag(trap_exit, true),
    S = #{name => Name, addrs => Addrs, opts => Opts, parent => Parent, sup => undefined,
          subs => [], sub_state => #{}, selected => undefined, conn => undefined, state => idle,
          pass => undefined, waiters => #{}, last_error => undefined, config => config_of(Opts)},
    publish(S),
    {ok, S, {continue, start_subchannels}}.

handle_continue(start_subchannels, #{parent := Parent, addrs := Addrs} = S) ->
    {subchannels, Sup, _, _} = lists:keyfind(subchannels, 1, supervisor:which_children(Parent)),
    Subs = [start_sub(Sup, A, S) || A <- Addrs],
    {noreply, S#{sup := Sup, subs := Subs, sub_state := maps:from_list([{P, idle} || {_, P} <- Subs])}}.

handle_call({pick, _WFR, _Deadline}, _From, #{state := ready, conn := C} = S) ->
    {reply, {ok, C}, S};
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
                  #{state := idle} -> start_pass(S1);
                  _ -> S1
              end};
handle_call(_Req, _From, S) ->
    {reply, {error, badreq}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({bgc_subchannel, Pid, St, Info}, #{sub_state := SS} = S) ->
    case maps:is_key(Pid, SS) of
        true -> {noreply, on_sub(Pid, St, Info, S#{sub_state := SS#{Pid := St}})};
        false -> {noreply, S}
    end;
handle_info({waiter_expired, Tag}, #{waiters := Ws} = S) ->
    case maps:take(Tag, Ws) of
        {#{mref := M}, Ws1} -> demonitor(M, [flush]), {noreply, S#{waiters := Ws1}};
        error -> {noreply, S}
    end;
handle_info({'DOWN', M, process, _, _}, #{waiters := Ws} = S) ->
    %% 排队的调用方没了
    {noreply, S#{waiters := maps:filter(fun(_, #{mref := M1}) -> M1 =/= M end, Ws)}};
handle_info({'EXIT', Pid, _}, #{subs := Subs, sup := Sup} = S) ->
    %% subchannel 崩了：同一地址重建一个，按 idle 处理
    case lists:keyfind(Pid, 2, Subs) of
        {Addr, Pid} ->
            New = start_sub(Sup, Addr, S),
            S1 = S#{subs := lists:keyreplace(Pid, 2, Subs, New),
                    sub_state := maps:put(element(2, New), idle, maps:remove(Pid, maps:get(sub_state, S)))},
            {noreply, on_sub(element(2, New), idle, undefined,
                             case S1 of
                                 #{selected := Pid} -> S1#{selected := element(2, New)};
                                 _ -> S1
                             end)};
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

start_sub(Sup, Addr, #{opts := Opts}) ->
    {ok, Pid} = bgc_subchannel_sup:start_subchannel(Sup, self(), Addr, Opts),
    link(Pid),
    {Addr, Pid}.

start_pass(#{subs := []} = S) ->
    set_state(transient_failure, S#{last_error := no_addresses});
start_pass(#{subs := [{_, P} | _]} = S) ->
    bgc_subchannel:connect(P),
    set_state(connecting, S#{pass := 1}).

on_sub(Pid, ready, Conn, #{selected := undefined} = S) ->
    %% 用这个；别的在连的断掉
    [bgc_subchannel:disconnect(P) || {_, P} <- maps:get(subs, S), P =/= Pid,
                                     lists:member(maps:get(P, maps:get(sub_state, S)), [connecting, ready])],
    S1 = set_state(ready, S#{selected := Pid, conn := Conn, pass := undefined}),
    reply_all({ok, Conn}, S1);
on_sub(Pid, ready, _Conn, #{selected := Sel} = S) when Pid =/= Sel ->
    bgc_subchannel:disconnect(Pid),
    S;
on_sub(Pid, transient_failure, Reason, #{pass := N, subs := Subs} = S0) when is_integer(N) ->
    S = S0#{last_error := Reason},
    case index_of(Pid, Subs) of
        N when N < length(Subs) ->
            {_, Next} = lists:nth(N + 1, Subs),
            bgc_subchannel:connect(Next),
            S#{pass := N + 1};
        N ->
            S1 = set_state(transient_failure, S#{pass := undefined}),
            %% 已在退避里的地址到期回 idle 时会再连（见 on_sub idle）
            fail_waiters(S1);
        _ ->
            S
    end;
on_sub(_Pid, transient_failure, Reason, S) ->
    S#{last_error := Reason};
on_sub(Pid, idle, _, #{selected := Pid} = S) ->
    S1 = set_state(idle, S#{selected := undefined, conn := undefined}),
    case maps:size(maps:get(waiters, S1)) of
        0 -> S1;
        _ -> start_pass(S1)
    end;
on_sub(Pid, idle, _, #{state := transient_failure} = S) ->
    bgc_subchannel:connect(Pid),
    S;
on_sub(_Pid, _St, _Info, S) ->
    S.

index_of(P, Subs) -> index_of(P, Subs, 1).
index_of(_, [], _) -> undefined;
index_of(P, [{_, P} | _], I) -> I;
index_of(P, [_ | T], I) -> index_of(P, T, I + 1).

%% 这一轮全失败：不等就绪的调用以 unavailable 失败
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
    S = S0#{state := St},
    publish(S),
    bg_telemetry:event(bg_telemetry:client_connection() ++ [state_change], #{},
                       #{channel => Name, from => Old, to => St}),
    S.

publish(#{name := Name, state := St, conn := C, config := Cfg} = S) ->
    persistent_term:put(?KEY(Name), #{channel => self(), state => St, conn => C, config => Cfg}),
    S.

%% 调用时用到的 channel 级配置
config_of(Opts) ->
    UA = case maps:get(user_agent_prefix, Opts, undefined) of
             undefined -> beamai_grpc:user_agent();
             P -> iolist_to_binary([P, " ", beamai_grpc:user_agent()])
         end,
    #{compression => maps:get(compression, Opts, identity),
      max_recv => maps:get(max_recv_message_size, Opts, bg_frame:default_max_recv()),
      max_send => maps:get(max_send_message_size, Opts, infinity),
      unary_interceptors => maps:get(unary_interceptors, Opts, []),
      stream_interceptors => maps:get(stream_interceptors, Opts, []),
      codecs => maps:get(codecs, Opts, []),
      user_agent => UA,
      recv_window => maps:get(recv_window, Opts, 1048576),
      send_buffer => maps:get(send_buffer, Opts, 1048576)}.
