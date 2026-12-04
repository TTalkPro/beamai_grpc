-module(bgs_conn_age).
-moduledoc """
连接年龄上限：gRPC 的 `MAX_CONNECTION_AGE` / `MAX_CONNECTION_AGE_GRACE`
（designs/grpc-server.md §12）。

每个 server 一个进程，定期 `ranch:procs/2` 扫描这个监听的连接：

- 第一次看到某个连接时记下时刻，给它算一个到期时刻：`年龄 ± 10%` 的抖动（同一批进来的
  连接不会同时到期）；
- 到期后 `sys:terminate/3` 让 cowboy 的连接进程走优雅关闭：和停机一样先发 GOAWAY，
  已经开着的流照常收发，流结束后连接才退出（客户端看到 GOAWAY 后会换一条新连接）；
- `max_connection_age_grace` 到期连接还没退出就 `exit(Pid, kill)`。

扫描间隔是年龄的 1/10（最少 1 s），所以到期时刻的精度就是扫描间隔；宽限期用定时器精确到
毫秒。宽限期之外 cowboy 还有 `goaway_complete_timeout`，`beamai_grpc_server` 把它设成宽限期
（`infinity` 即不限），两边一致。

`beamai_grpc_server:stop/1` 停掉这个进程；监听被 ranch 的监督树重启时，这个进程看到监听暂时不在，
每 500 ms 再看一次，连续 5 s 不在才退出（重启后接着扫，年龄从重新看到连接时算起）。
""".

-behaviour(gen_server).

-export([start/3, stop/1, age/1, grace/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

%% sys:terminate 的等待上限：cowboy 的 system_terminate 不会回复 sys 请求（它直接进入关闭
%% 流程），所以这里只能等超时；超时后我们自己看进程还在不在。
-define(SYS_TIMEOUT, 1000).
%% 监听不在时重看的间隔、最多等多久
-define(GONE_RETRY, 500).
-define(GONE_LIMIT, 5000).

%%--------------------------------------------------------------------
%% API

-doc "起一个（或替换掉已有的）连接年龄进程。`Age` 是毫秒，`Grace` 是毫秒或 `infinity`。".
-spec start(term(), pos_integer(), non_neg_integer() | infinity) -> {ok, pid()} | {error, term()}.
start(Name, Age, Grace) ->
    case gen_server:start({local, reg_name(Name)}, ?MODULE, {Name, Age, Grace}, []) of
        {ok, Pid} ->
            {ok, Pid};
        {error, {already_started, _}} ->
            %% 监听被重启时旧进程还在（它扫的是旧的监听），先停掉再起
            _ = stop(Name),
            start(Name, Age, Grace);
        Error ->
            Error
    end.

-doc "停掉这个 server 的连接年龄进程（没有就什么都不做）。".
-spec stop(term()) -> ok.
stop(Name) ->
    case whereis(reg_name(Name)) of
        undefined -> ok;
        Pid -> gen_server:stop(Pid, normal, 5000)
    end.

-doc "连接年龄上限（毫秒）。".
-spec age(term()) -> pos_integer() | undefined.
age(Name) ->
    case whereis(reg_name(Name)) of
        undefined -> undefined;
        Pid -> gen_server:call(Pid, age)
    end.

-doc "宽限期（毫秒或 `infinity`）。".
-spec grace(term()) -> non_neg_integer() | infinity | undefined.
grace(Name) ->
    case whereis(reg_name(Name)) of
        undefined -> undefined;
        Pid -> gen_server:call(Pid, grace)
    end.

%% 注册名必须是原子（`erlang:whereis/1` 不接受元组），server 名拼进来；
%% server 名不一定是原子（客户端测试用 {Case, I}），这时用哈希
reg_name(Name) when is_atom(Name) ->
    list_to_atom("bgs_conn_age_" ++ atom_to_list(Name));
reg_name(Name) ->
    list_to_atom("bgs_conn_age_" ++ integer_to_list(erlang:phash2(Name, 1 bsl 30))).

%%--------------------------------------------------------------------
%% gen_server

-spec init({term(), pos_integer(), non_neg_integer() | infinity}) -> {ok, map()}.
init({Name, Age, Grace}) ->
    Interval = max(1000, Age div 10),
    {ok, schedule(#{name => Name, age => Age, grace => Grace, interval => Interval,
                    conns => #{}, tref => undefined, gone_since => undefined})}.

handle_call(age, _From, State) -> {reply, maps:get(age, State), State};
handle_call(grace, _From, State) -> {reply, maps:get(grace, State), State};
handle_call(_Req, _From, State) -> {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) -> {noreply, State}.

handle_info(scan, State) ->
    case scan_connections(State) of
        {ok, Conns} ->
            {noreply, schedule(State#{conns => Conns, gone_since => undefined})};
        {error, _} ->
            %% 监听不在：可能正被监督树重启，等一会儿再看；一直不在就退出
            Now = erlang:monotonic_time(millisecond),
            case maps:get(gone_since, State) of
                undefined -> {noreply, schedule(State#{gone_since => Now}, ?GONE_RETRY)};
                Since when Now - Since < ?GONE_LIMIT -> {noreply, schedule(State, ?GONE_RETRY)};
                _ -> {stop, normal, State}
            end
    end;
handle_info({grace, Pid}, State) ->
    %% 宽限期到了：连接还没退出就杀掉
    Conns = maps:get(conns, State),
    case maps:get(Pid, Conns, undefined) of
        #{terminating := true} ->
            _ = is_process_alive(Pid) andalso exit(Pid, kill),
            {noreply, State#{conns => maps:remove(Pid, Conns)}};
        _ ->
            {noreply, State}
    end;
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    case maps:get(tref, State, undefined) of
        undefined -> ok;
        TRef -> _ = erlang:cancel_timer(TRef)
    end,
    ok.

%%--------------------------------------------------------------------
%% 扫描

scan_connections(State) ->
    Now = erlang:monotonic_time(millisecond),
    case connection_pids(maps:get(name, State)) of
        {ok, Procs} -> scan_connections(State, Now, Procs);
        error -> {error, listener_gone}
    end.

scan_connections(State, Now, Procs) ->
    Conns0 = maps:get(conns, State),
    %% 还在的连接
    Alive = maps:from_list([{P, true} || P <- Procs]),
    Conns1 = maps:filter(fun(Pid, _) -> maps:is_key(Pid, Alive) end, Conns0),
    %% 新出现的连接：记下到期时刻
    Age = maps:get(age, State),
    Conns2 = lists:foldl(fun(Pid, Acc) ->
                                 case maps:is_key(Pid, Acc) of
                                     true -> Acc;
                                     false -> Acc#{Pid => #{deadline => deadline(Now, Age), terminating => false}}
                                 end
                         end, Conns1, Procs),
    %% 到期的连接：开始优雅关闭
    {ok, maps:map(fun(Pid, C) ->
                          case C of
                              #{terminating := false, deadline := D} when Now >= D ->
                                  begin_close(Pid, maps:get(grace, State)),
                                  C#{terminating => true};
                              _ ->
                                  C
                          end
                  end, Conns2)}.

%% 到期时刻：年龄 ± 10% 的抖动
deadline(Now, Age) ->
    Now + Age + (rand:uniform(201) - 101) * Age div 1000.

%% 优雅关闭：`sys:terminate/3` 让 cowboy 发 GOAWAY 并等流结束。cowboy 不回复 sys 请求，
%% 所以这一步要放在单独的进程里做，不能挡住扫描。
begin_close(Pid, Grace) ->
    _ = spawn_monitor(fun() -> close_worker(Pid) end),
    case Grace of
        infinity -> ok;
        _ -> erlang:send_after(Grace, self(), {grace, Pid})
    end.

close_worker(Pid) ->
    _ = (catch sys:terminate(Pid, normal, ?SYS_TIMEOUT)),
    case is_process_alive(Pid) of
        true -> {alive, Pid};
        false -> {closed, Pid}
    end.

%%--------------------------------------------------------------------

schedule(State) -> schedule(State, maps:get(interval, State)).

schedule(State, Ms) ->
    case maps:get(tref, State, undefined) of
        undefined -> ok;
        TRef -> _ = erlang:cancel_timer(TRef)
    end,
    State#{tref => erlang:send_after(Ms, self(), scan)}.

%% 监听没了（停机、被监督树重启）时 ranch:procs/2 会抛异常
connection_pids(Name) ->
    try ranch:procs({beamai_grpc_server, Name}, connections) of
        Procs -> {ok, [P || P <- Procs, is_pid(P)]}
    catch
        _:_ -> error
    end.
