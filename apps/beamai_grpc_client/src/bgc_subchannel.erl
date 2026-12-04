-module(bgc_subchannel).
-moduledoc """
一个地址一个 subchannel，持有一个 gun 连接（designs/grpc-client.md §2、§4）。

状态：`idle → connecting → ready`；连接失败进 `transient_failure`，退避到期回 `idle`；
已连上的连接断开（`gun_down` / gun 进程退出 / GOAWAY）回 `idle`，等 channel 要求再连。

- 只有 channel 调 `connect/1` 才发起连接；gun 用 `retry => 0`，重连由这里按 `bgc_backoff` 决定；
- 每次状态变化给 channel 发 `{bgc_subchannel, self(), State, Info}`：`ready` 时 Info 是
  `{GunPid, Counter}`（Counter 是进行中调用数的 `counters`，调用方增减），`transient_failure` 时是
  失败原因。对 `connect/1` 总是回报一次当前状态；
- **GOAWAY**：gun 2.8.0 不把 GOAWAY 告诉连接的 owner，只在流上报错（last-stream-id 之后的流
  `{goaway, Code, _}`，之后新开的流 `closing`）。调用方看到时调 `goaway/3`：这里丢开这个连接
  （不关，让 gun 把进行中的流做完再自己退出）回 `idle`；Code 是 `enhance_your_calm` 时按
  too_many_pings 处理（拿不到 debug data，只能按错误码判断）。
  gun 支持 http2 选项 `notify_goaway` 时（`patches/gun-2.8.0-notify-goaway.patch`，等上游；运行时用
  `gun_http2:check_options/1` 探测）打开它：收到 `{gun_notify, Conn, goaway, #{error_code, debug_data}}`
  就回 `idle`，空闲连接上的 GOAWAY 也能发现，too_many_pings 按 A8 看 debug data，流上的报告只用来
  在通知到达之前不再选这个连接；
- **keepalive（A8）**：`keepalive => #{time, timeout, permit_without_calls}`。连上后每 `time` 毫秒
  检查一次，有进行中的调用（或 `permit_without_calls`）就 `gun:ping/1`，`timeout`（缺省 20 s）内没有
  ping_ack 就关连接；too_many_pings 时 `time` 翻倍。`time` 不小于 10 s（`min_time` 可调，测试用）。
- **channelz**（designs/channelz.md）：起来时登记 subchannel（父实体是选项 `channelz_parent`），每个连上的
  gun 连接登记一个 socket（拥有者是 gun 进程）；状态变化记 trace。计数都在 Counter 里（`bgc_call` 增减）：
  1 进行中、2～5 调用 started / succeeded / failed / 最近开始时间（按尝试计）、6～13 当前连接的
  streams started / succeeded / failed、messages sent / received、最近开流 / 发 / 收消息时间（换连接时清零）。
""".
-behaviour(gen_statem).

-export([start_link/3, connect/1, disconnect/1, goaway/3, state/1, info/1]).
-export([init/1, callback_mode/0, handle_event/4, terminate/3]).

-type state() :: idle | connecting | ready | transient_failure.
-export_type([state/0]).

-spec start_link(pid(), bgc_resolver:address(), map()) -> gen_statem:start_ret().
start_link(Channel, Addr, Opts) -> gen_statem:start_link(?MODULE, {Channel, Addr, Opts}, []).

-doc "要求连接（异步）；结果经 `{bgc_subchannel, ...}` 消息回报。".
-spec connect(pid()) -> ok.
connect(Pid) -> gen_statem:cast(Pid, connect).

-doc "断开（GOAWAY 后等进行中的流结束），回 `idle`。".
-spec disconnect(pid()) -> ok.
disconnect(Pid) -> gen_statem:cast(Pid, disconnect).

-doc """
调用方在流上看到这个连接在关（GOAWAY）；Code 是 GOAWAY 的错误码（`closing` 时 `undefined`）。同步：
返回时 channel 已收到状态变化的通知，之后的选择不会再选到这个连接。
""".
-spec goaway(pid(), pid(), atom()) -> ok.
goaway(Pid, Conn, Code) ->
    try gen_statem:call(Pid, {goaway, Conn, Code}, 5000)
    catch exit:_ -> ok
    end.

-spec state(pid()) -> state().
state(Pid) -> gen_statem:call(Pid, state).

-doc "调试 / 测试用：状态、地址、当前 keepalive 间隔、gun 是否支持 GOAWAY 通知。".
-spec info(pid()) -> map().
info(Pid) -> gen_statem:call(Pid, info).

%%--------------------------------------------------------------------

callback_mode() -> handle_event_function.

init({Channel, Addr, Opts}) ->
    process_flag(trap_exit, true),
    Ka = maps:get(keepalive, Opts, #{}),
    KaTime = case maps:get(time, Ka, infinity) of
                 infinity -> infinity;
                 T -> max(T, maps:get(min_time, Ka, 10000))
             end,
    {ok, idle, #{channel => Channel, addr => Addr, opts => Opts, conn => undefined, mref => undefined,
                 counter => counters:new(13, [write_concurrency]),
                 backoff => bgc_backoff:new(maps:get(backoff, Opts, #{})), retry_at => undefined,
                 ka_time => KaTime, ka_timeout => maps:get(timeout, Ka, 20000),
                 ka_permit => maps:get(permit_without_calls, Ka, false), ping => undefined,
                 notify => notify_goaway(), last_conn => undefined, penalized => undefined,
                 cz_id => cz_register(Addr, Opts)}}.

cz_register(Addr, Opts) ->
    Self = self(),
    Id = bg_channelz:register(subchannel, maps:get(channelz_parent, Opts, 0), addr_name(Addr),
                              fun() -> cz_data(Self, Addr) end, Self),
    bg_channelz:trace(Id, info, "Subchannel created"),
    Id.

handle_event({call, From}, state, St, _D) ->
    {keep_state_and_data, [{reply, From, St}]};
handle_event({call, From}, cz_counter, St, #{counter := C}) ->
    {keep_state_and_data, [{reply, From, {St, C}}]};
handle_event({call, From}, info, St, #{addr := A, ka_time := K}) ->
    {keep_state_and_data, [{reply, From, #{state => St, address => A, keepalive_time => K,
                                           goaway_notify => notify_goaway()}}]};

%% connect
handle_event(cast, connect, idle, D) ->
    start_connect(D);
handle_event(cast, connect, St, D) ->
    notify(St, St, D),
    keep_state_and_data;

%% disconnect
handle_event(cast, disconnect, St, #{conn := C} = D) when St =:= ready; St =:= connecting ->
    D1 = drop(D),
    _ = (St =:= ready) andalso gun:shutdown(C) =:= ok,
    _ = (St =:= connecting) andalso gun:close(C) =:= ok,
    to(idle, St, D1, []);
handle_event(cast, disconnect, _St, _D) ->
    keep_state_and_data;

%% GOAWAY：gun 的通知
handle_event(info, {gun_notify, C, goaway, #{error_code := Code, debug_data := Debug}}, ready,
             #{conn := C} = D) ->
    going_away(too_many_pings(C, Code, Debug, D), []);
%% 调用方在流上看到的（有通知时只是比通知先到）
handle_event({call, From}, {goaway, C, Code}, ready, #{conn := C} = D) ->
    %% 先通知 channel（to/4 里同步发出），再回复调用方
    going_away(stream_goaway(C, Code, D), [{reply, From, ok}]);
handle_event({call, From}, {goaway, C, Code}, _St, D) ->
    %% gun 在没有剩余流时收到 GOAWAY 会立刻断开：gun_down 可能先到，这里已回 idle
    {keep_state, stream_goaway(C, Code, D), [{reply, From, ok}]};

%% gun 的消息
handle_event(info, {gun_up, C, http2}, connecting, #{conn := C, backoff := B} = D) ->
    cz_socket(C, D),
    to(ready, connecting, D#{backoff := bgc_backoff:reset(B)}, keepalive_timer(D));
handle_event(info, {gun_up, C, Proto}, connecting, #{conn := C} = D) ->
    %% 对端没协商出 h2（例如 TLS 没有 ALPN h2）
    gun:close(C),
    fail({protocol, Proto}, connecting, drop(D));
handle_event(info, {gun_down, C, _, Reason, _Killed}, ready, #{conn := C} = D) ->
    lost(Reason, D);
handle_event(info, {gun_down, C, _, Reason, _}, connecting, #{conn := C} = D) ->
    gun:close(C),
    fail(Reason, connecting, drop(D));
handle_event(info, {'DOWN', M, process, C, Reason}, connecting, #{conn := C, mref := M} = D) ->
    fail(unwrap(Reason), connecting, D#{conn := undefined, mref := undefined});
handle_event(info, {'DOWN', M, process, C, Reason}, ready, #{conn := C, mref := M} = D) ->
    lost(unwrap(Reason), D#{mref := undefined});
handle_event(state_timeout, retry, transient_failure, D) ->
    to(idle, transient_failure, D, []);

%% keepalive
handle_event({timeout, keepalive}, ping, ready, #{conn := C, counter := Cnt, ka_permit := Permit} = D) ->
    case Permit orelse counters:get(Cnt, 1) > 0 of
        true ->
            Ref = gun:ping(C),
            {keep_state, D#{ping := Ref}, [{{timeout, ping_ack}, maps:get(ka_timeout, D), Ref}]};
        false ->
            {keep_state_and_data, keepalive_timer(D)}
    end;
handle_event(info, {gun_notify, C, ping_ack, Ref}, ready, #{conn := C, ping := Ref} = D) ->
    {keep_state, D#{ping := undefined}, [{{timeout, ping_ack}, cancel} | keepalive_timer(D)]};
handle_event({timeout, ping_ack}, Ref, ready, #{conn := C, ping := Ref} = D) ->
    %% 进行中的调用看到连接断开（DOWN）→ unavailable
    gun:close(C),
    lost(keepalive_timeout, D);

handle_event(info, {'EXIT', _, _}, _St, _D) ->
    keep_state_and_data;
handle_event(_Type, _Other, _St, _D) ->
    %% 旧连接的残留消息、过期的定时器、连接级 gun_error 等
    keep_state_and_data.

terminate(_Reason, _St, #{conn := C}) when is_pid(C) -> gun:close(C);
terminate(_Reason, _St, _D) -> ok.

%%--------------------------------------------------------------------

start_connect(#{addr := Addr, opts := Opts, backoff := B0} = D) ->
    Now = erlang:monotonic_time(millisecond),
    {Timeout, RetryAt, B} = bgc_backoff:attempt(Now, B0),
    GunOpts = gun_opts(Opts, Timeout, maps:get(notify, D)),
    Open = case Addr of
               {unix, Path} -> gun:open_unix(binary_to_list(Path), GunOpts);
               {Host, Port} -> gun:open(host(Host), Port, GunOpts)
           end,
    D1 = D#{backoff := B, retry_at := RetryAt},
    case Open of
        {ok, C} -> to(connecting, idle, D1#{conn := C, mref := monitor(process, C)}, []);
        {error, Reason} -> fail(Reason, idle, D1)
    end.

gun_opts(Opts, Timeout, Notify) ->
    Http2 = maps:merge(#{initial_stream_window_size => 1048576, initial_connection_window_size => 8388608},
                       maps:get(http2_opts, Opts, #{})),
    Http2N = case Notify of
                 true -> Http2#{notify_goaway => true};
                 false -> Http2
             end,
    Base = #{protocols => [http2], retry => 0, connect_timeout => Timeout, http2_opts => Http2N},
    case maps:get(transport, Opts, tcp) of
        tcp -> Base#{transport => tcp};
        tls -> Base#{transport => tls, tls_opts => maps:get(tls_opts, Opts, [])}
    end.

%% gun 是否认 http2 选项 notify_goaway（patches/gun-2.8.0-notify-goaway.patch，等上游）；不认的 gun
%% 给了会让 gun:open 报 options 错误
notify_goaway() ->
    case persistent_term:get({?MODULE, notify_goaway}, undefined) of
        undefined ->
            B = gun_http2:check_options(#{notify_goaway => true}) =:= ok,
            persistent_term:put({?MODULE, notify_goaway}, B),
            B;
        B -> B
    end.

host(H) when is_binary(H) -> binary_to_list(H);
host(H) -> H.

%% 连接失败：退避到 retry_at 再回 idle
fail(Reason, From, #{retry_at := At} = D) ->
    Wait = max(0, At - erlang:monotonic_time(millisecond)),
    to(transient_failure, From, D#{conn := undefined, last_error => Reason}, [{state_timeout, Wait, retry}]).

%% 已连上的连接断了：回 idle（与 grpc-go 一致，不马上重连）
lost(_Reason, #{conn := C} = D) ->
    D1 = drop(D),
    _ = is_pid(C) andalso gun:close(C) =:= ok,
    to(idle, ready, D1#{ping := undefined}, [{{timeout, keepalive}, cancel}, {{timeout, ping_ack}, cancel}]).

%% 不关连接：gun 会做完进行中的流再自己退出；同一连接之后的 GOAWAY（例如优雅停机的第二个）
%% 和其他消息按不匹配忽略
going_away(D, Actions) ->
    to(idle, ready, (drop(D))#{ping := undefined},
       [{{timeout, keepalive}, cancel}, {{timeout, ping_ack}, cancel} | Actions]).

%% 没有 GOAWAY 通知时只能按流上看到的错误码判断（拿不到 debug data）
stream_goaway(C, enhance_your_calm, #{notify := false} = D) -> too_many_pings(C, enhance_your_calm, any, D);
stream_goaway(_C, _Code, D) -> D.

%% A8：ENHANCE_YOUR_CALM + debug data "too_many_pings" → keepalive 间隔翻倍；每个连接最多一次
%% （同一连接上多个流都会报）
too_many_pings(C, enhance_your_calm, Debug, #{ka_time := T, penalized := P} = D)
  when T =/= infinity, C =/= P, (Debug =:= <<"too_many_pings">> orelse Debug =:= any) ->
    case C =:= maps:get(conn, D) orelse C =:= maps:get(last_conn, D) of
        true -> D#{ka_time := min(T * 2, 16#7ffffff), penalized := C};
        false -> D
    end;
too_many_pings(_C, _Code, _Debug, D) -> D.

keepalive_timer(#{ka_time := infinity}) -> [];
keepalive_timer(#{ka_time := T}) -> [{{timeout, keepalive}, T, ping}].

drop(#{mref := M, conn := C} = D) ->
    _ = is_reference(M) andalso demonitor(M, [flush]),
    D#{conn := undefined, mref := undefined, last_conn := case C of undefined -> maps:get(last_conn, D); _ -> C end}.

%%--------------------------------------------------------------------
%% channelz

addr_name({unix, Path}) -> ["unix:", Path];
addr_name({Host, Port}) when is_tuple(Host) -> io_lib:format("~ts:~b", [inet:ntoa(Host), Port]);
addr_name({Host, Port}) -> io_lib:format("~ts:~b", [Host, Port]).

%% 查询时调用（在查询方进程里）：问 subchannel 要状态与计数器
cz_data(Pid, Addr) ->
    {St, C} = gen_statem:call(Pid, cz_counter, 1000),
    M = #{calls_started => counters:get(C, 2), calls_succeeded => counters:get(C, 3),
          calls_failed => counters:get(C, 4), state => bg_channelz:state(St),
          target => unicode:characters_to_binary(addr_name(Addr))},
    case counters:get(C, 5) of
        0 -> M;
        T -> M#{last_call_started_timestamp => bg_channelz:timestamp(T)}
    end.

%% 连上：清零连接级计数，登记 socket（gun 进程退出即注销）
cz_socket(Conn, #{counter := C, cz_id := Parent, addr := Addr}) ->
    [counters:put(C, I, 0) || I <- lists:seq(6, 13)],
    Static = try gun:info(Conn) of
                 #{socket := Sock, transport := T} ->
                     Mod = case T of tcp -> inet; tls -> ssl end,
                     Sec = case T of
                               tls -> #{model => {tls, tls_info(Sock)}};
                               tcp -> undefined
                           end,
                     #{local => bg_channelz:address(ok_val(Mod:sockname(Sock))),
                       remote => bg_channelz:address(ok_val(Mod:peername(Sock))), security => Sec}
             catch _:_ -> #{}
             end,
    Name = addr_name(Addr),
    _ = bg_channelz:register(socket, Parent, Name,
                             fun() -> Static#{data => socket_data(C),
                                              remote_name => unicode:characters_to_binary(Name)} end, Conn),
    ok.

ok_val({ok, V}) -> V;
ok_val(_) -> undefined.

tls_info(Sock) ->
    Cipher = case ssl:connection_information(Sock, [selected_cipher_suite]) of
                 {ok, [{selected_cipher_suite, CS}]} -> #{cipher_suite => {other_name, cipher_name(CS)}};
                 _ -> #{}
             end,
    Remote = case ssl:peercert(Sock) of
                 {ok, Der} -> #{remote_certificate => Der};
                 _ -> #{}
             end,
    maps:merge(Cipher, Remote).

cipher_name(CS) ->
    try unicode:characters_to_binary(ssl:suite_to_str(CS))
    catch _:_ -> unicode:characters_to_binary(io_lib:format("~0tp", [CS]))
    end.

socket_data(C) ->
    D = #{streams_started => counters:get(C, 6), streams_succeeded => counters:get(C, 7),
          streams_failed => counters:get(C, 8), messages_sent => counters:get(C, 9),
          messages_received => counters:get(C, 10)},
    lists:foldl(fun({I, K}, Acc) ->
                        case counters:get(C, I) of
                            0 -> Acc;
                            T -> Acc#{K => bg_channelz:timestamp(T)}
                        end
                end, D, [{11, last_local_stream_created_timestamp}, {12, last_message_sent_timestamp},
                         {13, last_message_received_timestamp}]).

unwrap({shutdown, R}) -> R;
unwrap(R) -> R.

%% 换状态：通知 channel、发 telemetry、记 channelz trace
to(New, Old, D, Actions) ->
    notify(New, Old, D),
    _ = New =/= Old andalso
        bg_channelz:trace(maps:get(cz_id, D, 0), info,
                          io_lib:format("Subchannel state change to ~ts", [string:uppercase(atom_to_list(New))])) =:= ok,
    case New of
        Old -> {keep_state, D, Actions};
        _ -> {next_state, New, D, Actions}
    end.

notify(St, Old, #{channel := Ch, addr := A} = D) ->
    Info = case St of
               ready -> {maps:get(conn, D), maps:get(counter, D)};
               transient_failure -> maps:get(last_error, D, undefined);
               _ -> undefined
           end,
    Ch ! {bgc_subchannel, self(), St, Info},
    _ = St =/= Old andalso
        bg_telemetry:event([beamai_grpc, client, subchannel, state_change], #{},
                           #{address => A, from => Old, to => St}) =:= ok,
    ok.
