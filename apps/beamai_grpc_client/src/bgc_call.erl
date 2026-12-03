-module(bgc_call).
-moduledoc """
调用的实现（designs/grpc-client.md §5、§6）。数据面不经过 channel / subchannel 进程：调用方进程
自己 `gun:headers/data`，gun 的回复也直接发给调用方（`reply_to => self()`）。

流句柄是不可变 map（id、方法、编解码器、钩子、上下文）；随消息变化的状态（当前尝试的连接和
gun stream ref、拆帧缓冲、已解出未取走的消息、响应头、结果、重试状态、定时器）放在调用方的
进程字典 `{bgc_call, Id}` 里，所以句柄只能在创建它的进程里用。

- **接收背压**：gun 的 `flow` 按 DATA 帧计数（`gun_data_h` 每帧减 1），不是字节。开流时给
  `recv_window / 16 KiB` 帧（gun 缺省的最大帧 16 KiB），解出的消息都被取走（或缓冲里只有半条
  消息）时才 `gun:update_flow/3` 补回收到的帧数。
- **发送背压（近似）**：每交给 gun `send_buffer` 字节做一次同步调用（`gun:stream_info/2`），
  保证 gun 的邮箱不会无限堆积；cow_http2_machine 里排队的数据看不到，没有上限（M11 再评估）。
- **重试（A6）**：一个调用可以有多次尝试。收到响应头之前（没有"提交"）发出去的消息都缓存着
  （上限 `retry_buffer_size`，缺省 256 KiB，超过即提交），重试时在新的流上重放（含 END_STREAM）。
  - 按 retryPolicy 重试：尝试失败的状态在 `retryableStatusCodes` 里、次数没到 `maxAttempts`、
    retryThrottling 允许（令牌数 > 上限的一半）时，等 `random(0, 当前退避)` 再试；trailers 里有
    `grpc-retry-pushback-ms` 时等它给的时间（负数或不合法：不重试），之后退避从头算；
  - 透明重试（不计入 maxAttempts，不需要 retryPolicy）：确定服务端没处理过的流——GOAWAY
    之后被拒（`{goaway, _, _}`、`closing`）、RST_STREAM REFUSED_STREAM——立刻在新连接上重试，
    一个调用最多 10 次；
  - 第二次起的请求带 `grpc-previous-rpc-attempts`；
  - Trailers-Only 的失败不算提交；收到响应头即提交，之后的失败直接交给调用方。
- **GOAWAY**：gun 只在流上报（见 `bgc_subchannel`），这里看到就转告 subchannel。
- **结束**：收到 trailers（或 Trailers-Only）、RST_STREAM、连接断开、deadline、本地取消或本地出错
  （且不再重试）时调用结束，结果粘住：之后的 `recv` 先交出已解出的消息，再返回同一个结果。本地
  取消的流 `gun:cancel` 后与 gun 同步一次并 `gun:flush/1`，不在调用方邮箱里留残余消息。
- 结束的调用的状态只保留最近 32 个（之后句柄上的调用返回 `{error, closed}`）；unary 用完即删。
""".

-export([unary/4, open/3, send/3, close_send/1, recv/2, recv_all/2, cancel/1, headers/2, trailers/1,
         add_hooks/2, ctx/1]).

-export_type([stream/0]).

-opaque stream() :: #{'$bgc_stream' := true, id := reference(), owner := pid(), channel := term(),
                      method := map(), codec := module(), on_send := [fun((term()) -> term())],
                      on_recv := [fun((term()) -> term())], ctx := map()}.

-define(KEY(Id), {bgc_call, Id}).
-define(DONE_KEY, bgc_call_done).
-define(KEEP_DONE, 32).
%% gun 收的最大 DATA 帧（max_frame_size_received 的缺省值）
-define(MAX_FRAME, 16384).
-define(MAX_TRANSPARENT, 10).

%%====================================================================
%% unary

-spec unary(term(), map(), term(), map()) ->
    {ok, term(), #{headers := beamai_grpc:metadata(), trailers := beamai_grpc:metadata()}}
    | {error, beamai_grpc:grpc_error()}.
unary(Channel, Def, Req, Opts) ->
    case setup(Channel, Def, Opts) of
        {ok, Cfg, Ctx, Info} ->
            Inner = fun(Req1, Ctx1) -> do_unary(Channel, Def, Req1, Ctx1, Cfg) end,
            chain(maps:get(unary_interceptors, Cfg), Info, Inner, Req, Ctx);
        {error, _} = E ->
            E
    end.

do_unary(Channel, Def, Req, Ctx, Cfg) ->
    S0 = handle(Channel, Def, Ctx, Cfg),
    case do_open(S0, Ctx, Cfg) of
        {ok, S} ->
            try
                case send(S, Req, #{}) of
                    ok ->
                        ok = close_send(S),
                        collect_unary(S);
                    {error, _} = E ->
                        E
                end
            after
                forget(S)
            end;
        {error, _} = E ->
            E
    end.

collect_unary(S) ->
    case recv_all(S, infinity) of
        {ok, [Resp], Trailers} ->
            {ok, Resp, #{headers => headers_of(S), trailers => Trailers}};
        {ok, Msgs, _} ->
            {error, #{status => internal, message => iolist_to_binary(
                                                       io_lib:format("unary response had ~b messages",
                                                                     [length(Msgs)]))}};
        {error, E} when is_map(E) ->
            {error, E};
        {error, Other} ->
            {error, #{status => internal, message => iolist_to_binary(io_lib:format("unexpected: ~0p", [Other]))}}
    end.

headers_of(S) ->
    case get_st(S) of
        #{headers := Md} when is_list(Md) -> Md;
        _ -> []
    end.

%%====================================================================
%% 流

-doc "开流：选连接、发请求头。流拦截器在这里生效。".
-spec open(term(), map(), map()) -> {ok, stream()} | {error, beamai_grpc:grpc_error()}.
open(Channel, Def, Opts) ->
    case setup(Channel, Def, Opts) of
        {ok, Cfg, Ctx, Info} ->
            S0 = handle(Channel, Def, Ctx, Cfg),
            Inner = fun(S1, Ctx1) -> do_open(S1, Ctx1, Cfg) end,
            chain(maps:get(stream_interceptors, Cfg), Info, Inner, S0, Ctx);
        {error, _} = E ->
            E
    end.

-doc "挂消息钩子：`on_send` 在编码前、`on_recv` 在解码后，按挂上的顺序调用（与服务端一致）。".
-spec add_hooks(stream(), #{on_send => fun((term()) -> term()), on_recv => fun((term()) -> term())}) -> stream().
add_hooks(#{on_send := Ss, on_recv := Rs} = S, Hooks) ->
    S#{on_send := Ss ++ [F || {on_send, F} <- maps:to_list(Hooks)],
       on_recv := Rs ++ [F || {on_recv, F} <- maps:to_list(Hooks)]}.

-doc "开流时的调用上下文（`metadata`、`deadline`、`compression`、`wait_for_ready`、`channel`）。".
-spec ctx(stream()) -> map().
ctx(#{ctx := Ctx}) -> Ctx.

-spec send(stream(), term(), map()) -> ok | {error, beamai_grpc:grpc_error() | closed}.
send(S, Msg0, Opts) ->
    owner(S),
    case get_st(S) of
        undefined -> {error, closed};
        #{result := {error, E}} -> {error, E};
        #{result := {ok, _}} -> {error, closed};
        #{half_closed := true} -> {error, closed};
        St ->
            #{codec := Codec, on_send := Hooks, method := Def} = S,
            Msg = lists:foldl(fun(F, M) -> F(M) end, Msg0, Hooks),
            Compress = case maps:get(compress, Opts, true) of
                           true -> maps:get(encoding, St);
                           false -> identity
                       end,
            case encode(Codec, Msg, Def, input) of
                {ok, Bin} ->
                    case bg_frame:encode(Bin, #{compress => Compress, max_send => maps:get(max_send, St)}) of
                        {ok, Frame0} ->
                            Frame = iolist_to_binary(Frame0),
                            #{conn := C, ref := R} = St,
                            ok = gun:data(C, R, nofin, Frame),
                            put_st(S, sync_if_needed(buffer(Frame, St), byte_size(Frame))),
                            ok;
                        {error, E} ->
                            abort(S, St, E),
                            {error, E}
                    end;
                {error, E} ->
                    abort(S, St, E),
                    {error, E}
            end
    end.

%% 提交之前缓存发出的消息（重试时重放）；超过上限即提交
buffer(_F, #{committed := true} = St) -> St;
buffer(F, #{buffer := B, buffer_size := N, retry_buffer := Max} = St) ->
    case N + byte_size(F) of
        T when T > Max -> St#{committed := true, buffer := [], buffer_size := 0};
        T -> St#{buffer := [F | B], buffer_size := T}
    end.

sync_if_needed(#{conn := C, ref := R, unsynced := U0, send_buffer := Max} = St, N) ->
    case U0 + N of
        U when U >= Max -> _ = gun:stream_info(C, R), St#{unsynced := 0};
        U -> St#{unsynced := U}
    end.


-doc "关闭发送方向（END_STREAM）。重复调用无害。".
-spec close_send(stream()) -> ok.
close_send(S) ->
    owner(S),
    case get_st(S) of
        #{result := undefined, half_closed := false, conn := C, ref := R} = St ->
            ok = gun:data(C, R, fin, <<>>),
            put_st(S, St#{half_closed := true}),
            ok;
        _ ->
            ok
    end.

-doc """
取下一个事件：`{ok, Msg}`；响应头到了时先有一次 `{headers, Md}`（已用 `headers/2` 取过就没有；
Trailers-Only 的响应没有）；正常结束 `eos`；失败 `{error, grpc_error()}`；Timeout 毫秒内
什么都没等到 `{error, timeout}`（流不受影响）。
""".
-spec recv(stream(), timeout()) ->
    {ok, term()} | {headers, beamai_grpc:metadata()} | eos | {error, beamai_grpc:grpc_error() | timeout | closed}.
recv(S, Timeout) ->
    owner(S),
    case get_st(S) of
        undefined -> {error, closed};
        St -> step(S, St, until(Timeout))
    end.

step(S, #{headers := Md, headers_delivered := false} = St, _Until) when is_list(Md) ->
    put_st(S, St#{headers_delivered := true}),
    {headers, Md};
step(S, #{queue := Q0} = St, Until) ->
    case queue:out(Q0) of
        {{value, Bin}, Q} ->
            St1 = credit(St#{queue := Q}),
            #{codec := Codec, method := Def, on_recv := Hooks} = S,
            case decode(Codec, Bin, Def) of
                {ok, Msg} ->
                    put_st(S, St1),
                    {ok, lists:foldl(fun(F, M) -> F(M) end, Msg, Hooks)};
                {error, E} ->
                    abort(S, St1, E),
                    {error, E}
            end;
        {empty, _} ->
            case St of
                #{result := {ok, _}} -> eos;
                #{result := {error, E}} -> {error, E};
                _ ->
                    case wait(S, St, Until) of
                        timeout -> {error, timeout};
                        St1 -> step(S, St1, Until)
                    end
            end
    end.

-doc "收完：`{ok, Msgs, Trailers}`。忽略 `{headers, _}` 事件；Timeout 是整体的。".
-spec recv_all(stream(), timeout()) ->
    {ok, [term()], beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error() | timeout | closed}.
recv_all(S, Timeout) ->
    recv_all(S, until(Timeout), []).

recv_all(S, Until, Acc) ->
    case recv(S, left(Until)) of
        {ok, M} -> recv_all(S, Until, [M | Acc]);
        {headers, _} -> recv_all(S, Until, Acc);
        eos ->
            {ok, Trailers} = trailers(S),
            {ok, lists:reverse(Acc), Trailers};
        {error, _} = E -> E
    end.

-doc "等响应头：`{ok, Md}`；Trailers-Only 的成功响应是 `{ok, []}`。之后 `recv` 不再交出 `{headers, _}`。".
-spec headers(stream(), timeout()) -> {ok, beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error() | timeout | closed}.
headers(S, Timeout) ->
    owner(S),
    headers_loop(S, until(Timeout)).

headers_loop(S, Until) ->
    case get_st(S) of
        undefined -> {error, closed};
        #{headers := Md} = St when is_list(Md) ->
            put_st(S, St#{headers_delivered := true}),
            {ok, Md};
        #{result := {ok, _}} -> {ok, []};
        #{result := {error, E}} -> {error, E};
        St ->
            case wait(S, St, Until) of
                timeout -> {error, timeout};
                _ -> headers_loop(S, Until)
            end
    end.

-doc "trailers（不等待）：调用已正常结束时 `{ok, Md}`，失败时 `{error, E}`，还没结束 `{error, not_finished}`。".
-spec trailers(stream()) -> {ok, beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error() | not_finished | closed}.
trailers(S) ->
    owner(S),
    case get_st(S) of
        undefined -> {error, closed};
        #{result := {ok, Md}} -> {ok, Md};
        #{result := {error, E}} -> {error, E};
        _ -> {error, not_finished}
    end.

-doc "取消（RST_STREAM CANCEL）。之后的 `recv` 返回 `cancelled`。".
-spec cancel(stream()) -> ok.
cancel(S) ->
    owner(S),
    case get_st(S) of
        #{result := undefined} = St ->
            abort(S, St, #{status => cancelled, message => <<"cancelled by client">>});
        _ ->
            ok
    end,
    ok.

%%====================================================================
%% 开流

setup(Channel, #{service := Svc, name := Name} = Def, Opts) ->
    case bgc_channel:config(Channel) of
        {ok, Cfg} ->
            MC = bgc_service_config:method_config(maps:get(service_config, Cfg), Svc, Name),
            case deadline(Opts, MC) of
                {ok, Deadline} ->
                    Ctx = #{channel => Channel, deadline => Deadline,
                            metadata => maps:get(metadata, Opts, []),
                            compression => maps:get(compression, Opts, maps:get(compression, Cfg)),
                            wait_for_ready => maps:get(wait_for_ready, Opts, maps:get(wait_for_ready, MC, false))},
                    Info = Def#{method => Name},
                    {ok, Cfg#{codec => maps:get(codec, Opts, bg_codec_proto),
                              max_send := min_size(maps:get(max_send, Cfg), maps:get(max_request, MC, infinity)),
                              max_recv := min_size(maps:get(max_recv, Cfg), maps:get(max_response, MC, infinity)),
                              policy => maps:get(retry, MC, undefined)}, Ctx, Info};
                error ->
                    {error, #{status => internal, message => <<"invalid deadline / timeout option">>}}
            end;
        error ->
            {error, #{status => unavailable, message => <<"no such channel">>}}
    end.

min_size(infinity, B) -> B;
min_size(A, infinity) -> A;
min_size(A, B) -> min(A, B).

%% timeout（相对毫秒）、deadline（相对毫秒或 {abs, 单调毫秒}）、service config 的 timeout 取最早的
deadline(Opts, MC) ->
    try
        Ds = [case K of
                  timeout -> bg_timeout:deadline(V);
                  deadline when is_integer(V) -> bg_timeout:deadline(V);
                  deadline -> {abs, A} = V, A
              end || {K, V} <- maps:to_list(maps:with([timeout, deadline], Opts)), V =/= infinity],
        Cfg = case MC of
                  #{timeout := T} -> [bg_timeout:deadline(T)];
                  _ -> []
              end,
        {ok, lists:min([infinity | Ds ++ Cfg])}
    catch
        _:_ -> error
    end.

handle(Channel, Def, Ctx, Cfg) ->
    #{'$bgc_stream' => true, id => make_ref(), owner => self(), channel => Channel, method => Def,
      codec => maps:get(codec, Cfg), on_send => [], on_recv => [], ctx => Ctx}.

do_open(S0, #{deadline := Deadline} = Ctx, Cfg) ->
    S = S0#{ctx := Ctx},
    case bg_timeout:remaining(Deadline) of
        0 ->
            {error, #{status => deadline_exceeded, message => <<"deadline exceeded before the call started">>}};
        _ ->
            case request_headers(S, Ctx, Cfg) of
                {ok, Hs, Enc} -> start(S, Hs, Enc, Cfg);
                {error, _} = E -> E
            end
    end.

request_headers(#{codec := Codec}, #{deadline := D, metadata := Md, compression := Comp}, Cfg) ->
    Enc = case Comp of
              undefined -> identity;
              <<"identity">> -> identity;
              _ -> Comp
          end,
    case Enc =:= identity orelse bg_compress:is_supported(Enc) of
        false ->
            {error, #{status => internal, message => <<"unsupported compression: ", Enc/binary>>}};
        true ->
            try
                {ok, bg_headers:request_headers(#{deadline => D, subtype => Codec:content_subtype(),
                                                  encoding => Enc, user_agent => maps:get(user_agent, Cfg),
                                                  metadata => Md}), Enc}
            catch
                error:{bg_metadata, R} ->
                    {error, #{status => internal,
                              message => iolist_to_binary(io_lib:format("invalid metadata: ~0p", [R]))}}
            end
    end.

start(#{method := Def, channel := Channel, ctx := #{deadline := Deadline}} = S, Hs, Enc, Cfg) ->
    Meta = #{channel => Channel, service => maps:get(service, Def), method => maps:get(name, Def)},
    T0 = bg_telemetry:start(bg_telemetry:client_rpc(), Meta),
    Activity = maps:get(activity, Cfg),
    counters:add(Activity, 1, 1),
    counters:add(Activity, 2, 1),
    TRef = case Deadline of
               infinity -> undefined;
               _ -> erlang:start_timer(bg_timeout:remaining(Deadline), self(), {bgc_deadline, maps:get(id, S)})
           end,
    Policy = maps:get(policy, Cfg),
    St0 = #{%% 调用级
            tref => TRef, t0 => T0, meta => Meta, activity => Activity, hs => Hs,
            encoding => Enc, max_send => maps:get(max_send, Cfg), max_recv => maps:get(max_recv, Cfg),
            send_buffer => maps:get(send_buffer, Cfg), recv_window => maps:get(recv_window, Cfg),
            retry_buffer => maps:get(retry_buffer, Cfg), policy => Policy, throttle => maps:get(throttle, Cfg),
            attempts => 0, policy_attempts => 1, transparent => 0,
            backoff => case Policy of undefined -> undefined; #{initial_backoff := I} -> I end,
            committed => false, buffer => [], buffer_size => 0, half_closed => false,
            headers => undefined, headers_delivered => false, queue => queue:new(), result => undefined,
            %% 尝试级
            conn => undefined, ref => undefined, mref => undefined, sub => undefined, sub_counter => undefined,
            frame => undefined, owed => 0, unsynced => 0, bad_conn => undefined},
    case start_attempt(S, St0) of
        {ok, St} ->
            put_st(S, St),
            {ok, S};
        {error, E} ->
            _ = finish(S, St0, {error, E}),
            forget(S),
            {error, E}
    end.

%% 一次尝试：选连接、发请求头、重放缓存的消息
start_attempt(#{channel := Channel, method := #{path := Path}, ctx := #{deadline := D, wait_for_ready := WFR}},
              #{hs := Hs0, attempts := N, recv_window := Win, buffer := Buf, half_closed := HC,
                bad_conn := Bad} = St) ->
    case bgc_channel:pick(Channel, D, WFR, Bad) of
        {ok, {Conn, Sub, Cnt}} ->
            MRef = monitor(process, Conn),
            Hs = case N of
                     0 -> Hs0;
                     _ -> Hs0 ++ [{<<"grpc-previous-rpc-attempts">>, integer_to_binary(N)}]
                 end,
            R = gun:headers(Conn, <<"POST">>, Path, Hs, #{reply_to => self(), flow => max(1, Win div ?MAX_FRAME)}),
            counters:add(Cnt, 1, 1),
            [ok = gun:data(Conn, R, nofin, F) || F <- lists:reverse(Buf)],
            _ = HC andalso gun:data(Conn, R, fin, <<>>) =:= ok,
            {ok, St#{conn := Conn, ref := R, mref := MRef, sub := Sub, sub_counter := Cnt, attempts := N + 1,
                     frame := undefined, owed := 0, unsynced := 0}};
        {error, _} = E ->
            E
    end.

%% 结束当前尝试；cancel 时取消对端的流并清掉残余消息
end_attempt(#{conn := undefined} = St, _How) -> St;
end_attempt(#{conn := C, ref := R, mref := M, sub_counter := Cnt} = St, How) ->
    _ = is_reference(M) andalso demonitor(M, [flush]),
    counters:sub(Cnt, 1, 1),
    case How of
        cancel ->
            ok = gun:cancel(C, R),
            _ = (catch gun:stream_info(C, R)),
            gun:flush(R);
        done ->
            ok
    end,
    St#{conn := undefined, ref := undefined, mref := undefined, sub := undefined, sub_counter := undefined,
        frame := undefined}.

%%====================================================================
%% 接收

wait(#{id := Id} = S, #{conn := C, ref := R, mref := M, tref := T} = St, Until) ->
    receive
        {gun_inform, C, R, _, _} -> St;
        {gun_response, C, R, IsFin, Status, Hs} -> on_response(S, St, IsFin, Status, Hs);
        {gun_data, C, R, IsFin, Data} -> on_data(S, St, IsFin, Data);
        {gun_trailers, C, R, Hs} -> on_trailers(S, St, Hs);
        {gun_error, C, R, Reason} -> on_stream_error(S, St, Reason);
        {'DOWN', M, process, C, noproc} ->
            %% 选到的连接刚好已经退出：请求没离开本机，透明重试
            transparent(S, St#{mref := undefined, bad_conn := C},
                        #{status => unavailable, message => <<"connection closed: noproc">>});
        {'DOWN', M, process, C, Reason} ->
            failed(S, St#{mref := undefined}, #{status => unavailable,
                                                message => iolist_to_binary(io_lib:format("connection closed: ~0p",
                                                                                          [Reason]))},
                   undefined, done);
        {timeout, T, {bgc_deadline, Id}} ->
            abort(S, St#{tref := undefined}, #{status => deadline_exceeded, message => <<"deadline exceeded">>})
    after left(Until) ->
        timeout
    end.

on_response(S, St, fin, Status, Hs) ->
    %% Trailers-Only（或非 200 且没有响应体）：没有提交
    case Status of
        200 -> attempt_result(S, St, bg_error:from_trailers(Hs, 200), Hs, done);
        _ -> attempt_result(S, St, bg_headers:parse_response(Status, Hs), Hs, done)
    end;
on_response(S, St, nofin, Status, Hs) ->
    case bg_headers:parse_response(Status, Hs) of
        {ok, #{encoding := Enc, metadata := Md}} ->
            put_st(S, St#{headers := Md, committed := true, buffer := [], buffer_size := 0,
                          frame := bg_frame:new(#{max_recv => maps:get(max_recv, St), encoding => Enc})});
        {error, E} ->
            failed(S, St, E, pushback(Hs), cancel)
    end.

attempt_result(S, St, {ok, Md}, _Hs, How) ->
    finish(S, end_attempt(St#{headers := none, headers_delivered := true}, How), {ok, Md});
attempt_result(S, St, {error, E}, Hs, How) ->
    failed(S, St, E, pushback(Hs), How).

on_data(S, #{frame := undefined} = St, _IsFin, _Data) ->
    abort(S, St, #{status => internal, message => <<"DATA before response headers">>});
on_data(S, #{frame := F0, queue := Q0, owed := Owed} = St0, IsFin, Data) ->
    case bg_frame:push(Data, F0) of
        {ok, Msgs, F} ->
            St = credit(St0#{frame := F, queue := queue:join(Q0, queue:from_list(Msgs)), owed := Owed + 1}),
            case IsFin of
                nofin -> put_st(S, St);
                fin ->
                    %% 有 DATA 没有 trailers：缺 grpc-status
                    Res = case bg_frame:finish(F) of
                              ok -> bg_error:from_trailers([], 200);
                              {error, E} -> {error, E}
                          end,
                    finish(S, end_attempt(St, done), Res)
            end;
        {error, E} ->
            abort(S, St0, E)
    end.

on_trailers(S, #{frame := F} = St, Hs) ->
    Res = case F =:= undefined orelse bg_frame:finish(F) of
              {error, _} = E -> E;
              _ -> bg_error:from_trailers(Hs, 200)
          end,
    finish(S, end_attempt(St, done), Res).

on_stream_error(S, #{conn := C, sub := Sub} = St, Reason) ->
    case Reason of
        closing ->
            bgc_subchannel:goaway(Sub, C, undefined),
            transparent(S, St#{bad_conn := C}, #{status => unavailable, message => <<"connection is closing">>});
        {goaway, Code, _} ->
            bgc_subchannel:goaway(Sub, C, Code),
            transparent(S, St#{bad_conn := C}, #{status => unavailable,
                                 message => iolist_to_binary(io_lib:format("connection is going away: ~0p", [Code]))});
        {stream_error, refused_stream, _} ->
            transparent(S, St, #{status => unavailable, message => <<"stream refused by server">>});
        {stream_error, Code, _} ->
            St1 = case bg_status:from_rst_stream(Code, server) of
                      none -> internal;
                      X -> X
                  end,
            failed(S, St, #{status => St1, message => iolist_to_binary(
                                                        io_lib:format("stream reset by server: ~ts", [Code]))},
                   undefined, done);
        _ ->
            failed(S, St, #{status => unavailable,
                            message => iolist_to_binary(io_lib:format("stream failed: ~0p", [Reason]))},
                   undefined, done)
    end.

%% 已解出的消息都被取走时补回窗口（单位：帧）
credit(#{owed := Owed, queue := Q, conn := C, ref := R} = St) when Owed > 0, is_pid(C) ->
    case queue:is_empty(Q) of
        true ->
            ok = gun:update_flow(C, R, Owed),
            St#{owed := 0};
        false ->
            St
    end;
credit(St) ->
    St.

%%====================================================================
%% 重试

%% 确定没被处理过：不计次数，立刻再试
transparent(S, #{committed := false, transparent := N} = St, _E) when N < ?MAX_TRANSPARENT ->
    retry_after(S, end_attempt(St#{transparent := N + 1}, done), 0);
transparent(S, St, E) ->
    failed(S, St, E, undefined, done).

%% 一次尝试失败：按 retryPolicy 决定重试还是结束
failed(S, St0, #{status := Status} = E, Pushback, How) ->
    St = end_attempt(St0, How),
    throttle_failure(Status, St),
    case retry_delay(Status, Pushback, St) of
        {retry, Delay, St1} -> retry_after(S, St1#{policy_attempts := maps:get(policy_attempts, St1) + 1}, Delay);
        no -> finish(S, St, {error, E})
    end.

retry_delay(_Status, _Pushback, #{committed := true}) -> no;
retry_delay(_Status, _Pushback, #{policy := undefined}) -> no;
retry_delay(Status, Pushback, #{policy := #{codes := Codes, max_attempts := Max} = P, policy_attempts := N,
                                backoff := Cur} = St) ->
    case lists:member(Status, Codes) andalso N < Max andalso throttle_ok(St) of
        false -> no;
        true ->
            case Pushback of
                undefined ->
                    Next = min(Cur * maps:get(multiplier, P), maps:get(max_backoff, P)),
                    {retry, round(rand:uniform() * Cur), St#{backoff := Next}};
                {ok, Ms} ->
                    {retry, Ms, St#{backoff := maps:get(initial_backoff, P)}};
                stop ->
                    no
            end
    end.

%% 等 Delay 毫秒再开新的尝试；期间 deadline 到了就结束
retry_after(#{id := Id} = S, #{tref := T} = St, Delay) ->
    Wait = receive
               {timeout, T, {bgc_deadline, Id}} -> deadline
           after Delay -> ok
           end,
    case Wait of
        deadline ->
            finish(S, St#{tref := undefined}, {error, #{status => deadline_exceeded, message => <<"deadline exceeded">>}});
        ok ->
            case start_attempt(S, St) of
                {ok, St1} -> put_st(S, St1);
                {error, E} -> finish(S, St, {error, E})
            end
    end.

pushback(Hs) ->
    case lists:keyfind(<<"grpc-retry-pushback-ms">>, 1, Hs) of
        false -> undefined;
        {_, V} ->
            try binary_to_integer(bg_metadata:trim(V)) of
                N when N >= 0 -> {ok, N};
                _ -> stop
            catch
                error:badarg -> stop
            end
    end.

throttle_ok(#{throttle := undefined}) -> true;
throttle_ok(#{throttle := #{tokens := A, max_tokens := Max}}) -> atomics:get(A, 1) > Max * 500.

throttle_failure(_Status, #{throttle := undefined}) -> ok;
throttle_failure(Status, #{throttle := #{tokens := A}, policy := #{codes := Codes}}) ->
    case lists:member(Status, Codes) of
        true -> bounded_add(A, -1000, 0, infinity);
        false -> ok
    end;
throttle_failure(_Status, _St) -> ok.

throttle_success(#{throttle := undefined}) -> ok;
throttle_success(#{throttle := #{tokens := A, max_tokens := Max, token_ratio_milli := R}}) ->
    bounded_add(A, R, 0, Max * 1000).

bounded_add(A, D, Lo, Hi) ->
    Old = atomics:get(A, 1),
    New = case Hi of
              infinity -> max(Lo, Old + D);
              _ -> min(Hi, max(Lo, Old + D))
          end,
    case atomics:compare_exchange(A, 1, Old, New) of
        ok -> ok;
        _ -> bounded_add(A, D, Lo, Hi)
    end.

%%====================================================================
%% 结束

%% 本地结束：取消对端的流再收尾
abort(S, #{result := undefined} = St, E) ->
    finish(S, end_attempt(St, cancel), {error, E});
abort(_S, St, _E) ->
    St.

finish(#{id := Id} = S, #{tref := T, t0 := T0, meta := Meta, activity := A} = St0, Result) ->
    St = end_attempt(St0, done),
    cancel_timer(T, Id),
    counters:sub(A, 1, 1),
    Status = case Result of
                 {ok, _} -> throttle_success(St), ok;
                 {error, #{status := St1}} -> St1
             end,
    bg_telemetry:stop(bg_telemetry:client_rpc(), T0, Meta#{status => Status}),
    St2 = St#{result := Result, tref := undefined, buffer := [], buffer_size := 0},
    put_st(S, St2),
    remember_done(Id),
    St2.

cancel_timer(undefined, _Id) -> ok;
cancel_timer(T, Id) ->
    _ = erlang:cancel_timer(T),
    receive {timeout, T, {bgc_deadline, Id}} -> ok after 0 -> ok end.

%% 结束的调用只留最近 ?KEEP_DONE 个
remember_done(Id) ->
    Done = [Id | lists:delete(Id, get_done())],
    case length(Done) > ?KEEP_DONE of
        true ->
            {Keep, Drop} = lists:split(?KEEP_DONE, Done),
            [erase(?KEY(D)) || D <- Drop],
            put(?DONE_KEY, Keep);
        false ->
            put(?DONE_KEY, Done)
    end.

get_done() ->
    case get(?DONE_KEY) of
        undefined -> [];
        L -> L
    end.

forget(#{id := Id} = S) ->
    case get_st(S) of
        #{result := undefined} = St -> abort(S, St, #{status => cancelled, message => <<"call abandoned">>});
        _ -> ok
    end,
    erase(?KEY(Id)),
    put(?DONE_KEY, lists:delete(Id, get_done())),
    ok.

%%====================================================================

get_st(#{id := Id}) -> get(?KEY(Id)).

put_st(#{id := Id}, St) ->
    put(?KEY(Id), St),
    St.

owner(#{owner := O}) when O =:= self() -> ok;
owner(S) -> erlang:error({not_owner, S}).

encode(Codec, Msg, Def, Dir) ->
    bg_codec:encode(Codec, Msg, codec_ctx(Def, Dir)).

decode(Codec, Bin, Def) ->
    bg_codec:decode(Codec, Bin, codec_ctx(Def, output)).

codec_ctx(Def, Dir) ->
    Ctx = #{type => maps:get(Dir, Def)},
    case Def of
        #{pb_module := Pb} -> Ctx#{pb_module => Pb};
        _ -> Ctx
    end.

until(infinity) -> infinity;
until(Ms) -> erlang:monotonic_time(millisecond) + Ms.

left(infinity) -> infinity;
left(Until) -> max(0, Until - erlang:monotonic_time(millisecond)).

%% 拦截器链：第一个在最外层（与服务端一致）
chain(Interceptors, Info, Inner, Arg, Ctx) ->
    Next = lists:foldr(fun(I, N) -> fun(A, C) -> I(A, C, Info, N) end end, Inner, Interceptors),
    Next(Arg, Ctx).
