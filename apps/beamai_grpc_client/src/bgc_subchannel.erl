-module(bgc_subchannel).
-moduledoc """
一个地址一个 subchannel，持有一个 gun 连接（designs/grpc-client.md §2）。

状态：`idle → connecting → ready`；连接失败进 `transient_failure`，退避到期回 `idle`；
已连上的连接断开（`gun_down` / gun 进程退出）回 `idle`，等 channel 下一次要求再连。

- 只有 channel 调 `connect/1` 才发起连接（缺省不主动重连）；
- gun 用 `retry => 0`：重连由这里按退避（`bgc_backoff`）决定，不交给 gun；
- 每次状态变化给 channel 发 `{bgc_subchannel, self(), State, Info}`：`ready` 时 Info 是 gun
  的 pid，`transient_failure` 时是失败原因，其余 `undefined`。对 `connect/1` 总是回报一次当前状态，
  channel 据此推进 pick_first（已在退避中的地址立刻回 `transient_failure`）。
""".
-behaviour(gen_statem).

-export([start_link/3, connect/1, disconnect/1, state/1]).
-export([init/1, callback_mode/0, handle_event/4, terminate/3]).

-type state() :: idle | connecting | ready | transient_failure.
-export_type([state/0]).

-spec start_link(pid(), bgc_channel:address(), map()) -> gen_statem:start_ret().
start_link(Channel, Addr, Opts) -> gen_statem:start_link(?MODULE, {Channel, Addr, Opts}, []).

-doc "要求连接（异步）；结果经 `{bgc_subchannel, ...}` 消息回报。".
-spec connect(pid()) -> ok.
connect(Pid) -> gen_statem:cast(Pid, connect).

-doc "断开（GOAWAY 后等进行中的流结束），回 `idle`。".
-spec disconnect(pid()) -> ok.
disconnect(Pid) -> gen_statem:cast(Pid, disconnect).

-spec state(pid()) -> state().
state(Pid) -> gen_statem:call(Pid, state).

%%--------------------------------------------------------------------

callback_mode() -> handle_event_function.

init({Channel, Addr, Opts}) ->
    process_flag(trap_exit, true),
    {ok, idle, #{channel => Channel, addr => Addr, opts => Opts, conn => undefined, mref => undefined,
                 backoff => bgc_backoff:new(maps:get(backoff, Opts, #{})), retry_at => undefined}}.

handle_event({call, From}, state, St, _D) ->
    {keep_state_and_data, [{reply, From, St}]};

%% connect
handle_event(cast, connect, idle, D) ->
    start_connect(D);
handle_event(cast, connect, St, #{conn := C} = D) ->
    notify(St, info(St, C, D), D),
    keep_state_and_data;

%% disconnect
handle_event(cast, disconnect, St, #{conn := C} = D) when St =:= ready; St =:= connecting ->
    D1 = drop(D),
    _ = (St =:= ready) andalso gun:shutdown(C) =:= ok,
    _ = (St =:= connecting) andalso gun:close(C) =:= ok,
    notify(idle, undefined, D1),
    {next_state, idle, D1};
handle_event(cast, disconnect, _St, _D) ->
    keep_state_and_data;

%% gun 的消息
handle_event(info, {gun_up, C, http2}, connecting, #{conn := C, backoff := B} = D) ->
    notify(ready, C, D),
    {next_state, ready, D#{backoff := bgc_backoff:reset(B)}};
handle_event(info, {gun_up, C, Proto}, connecting, #{conn := C} = D) ->
    %% 对端没协商出 h2（例如 TLS 没有 ALPN h2）
    gun:close(C),
    fail({protocol, Proto}, drop(D));
handle_event(info, {gun_down, C, _, Reason, _Killed}, ready, #{conn := C} = D) ->
    lost(Reason, D);
handle_event(info, {gun_down, C, _, Reason, _}, connecting, #{conn := C} = D) ->
    gun:close(C),
    fail(Reason, drop(D));
handle_event(info, {'DOWN', M, process, C, Reason}, connecting, #{conn := C, mref := M} = D) ->
    fail(unwrap(Reason), D#{conn := undefined, mref := undefined});
handle_event(info, {'DOWN', M, process, C, Reason}, ready, #{conn := C, mref := M} = D) ->
    lost(unwrap(Reason), D#{mref := undefined});
handle_event(state_timeout, retry, transient_failure, D) ->
    notify(idle, undefined, D),
    {next_state, idle, D};
handle_event(info, {'EXIT', _, _}, _St, _D) ->
    keep_state_and_data;
handle_event(info, _Other, _St, _D) ->
    %% 旧连接的残留消息、gun_notify、连接级 gun_error 等
    keep_state_and_data.

terminate(_Reason, _St, #{conn := C}) when is_pid(C) -> gun:close(C);
terminate(_Reason, _St, _D) -> ok.

%%--------------------------------------------------------------------

start_connect(#{addr := {Host, Port}, opts := Opts, backoff := B0} = D) ->
    Now = erlang:monotonic_time(millisecond),
    {Timeout, RetryAt, B} = bgc_backoff:attempt(Now, B0),
    GunOpts = gun_opts(Opts, Timeout),
    case gun:open(host(Host), Port, GunOpts) of
        {ok, C} ->
            D1 = D#{conn := C, mref := monitor(process, C), backoff := B, retry_at := RetryAt},
            notify(connecting, undefined, D1),
            {next_state, connecting, D1};
        {error, Reason} ->
            fail(Reason, D#{backoff := B, retry_at := RetryAt})
    end.

gun_opts(Opts, Timeout) ->
    Http2 = maps:merge(#{initial_stream_window_size => 1048576, initial_connection_window_size => 8388608},
                       maps:get(http2_opts, Opts, #{})),
    Base = #{protocols => [http2], retry => 0, connect_timeout => Timeout, http2_opts => Http2},
    case maps:get(transport, Opts, tcp) of
        tcp -> Base#{transport => tcp};
        tls -> Base#{transport => tls, tls_opts => maps:get(tls_opts, Opts, [])}
    end.

host(H) when is_binary(H) -> binary_to_list(H);
host(H) -> H.

%% 连接失败：退避到 retry_at 再回 idle
fail(Reason, #{retry_at := At} = D) ->
    notify(transient_failure, Reason, D),
    Wait = max(0, At - erlang:monotonic_time(millisecond)),
    {next_state, transient_failure, D#{conn := undefined}, [{state_timeout, Wait, retry}]}.

%% 已连上的连接断了：回 idle（与 grpc-go 一致，不马上重连）
lost(_Reason, #{conn := C} = D) ->
    D1 = drop(D),
    _ = is_pid(C) andalso gun:close(C) =:= ok,
    notify(idle, undefined, D1),
    {next_state, idle, D1}.

drop(#{mref := M} = D) ->
    _ = is_reference(M) andalso demonitor(M, [flush]),
    D#{conn := undefined, mref := undefined}.

unwrap({shutdown, R}) -> R;
unwrap(R) -> R.

info(ready, C, _D) -> C;
info(_, _, _) -> undefined.

notify(St, Info, #{channel := Ch}) ->
    Ch ! {bgc_subchannel, self(), St, Info},
    ok.
