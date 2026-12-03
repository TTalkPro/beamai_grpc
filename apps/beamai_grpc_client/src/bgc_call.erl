-module(bgc_call).
-moduledoc """
调用的实现（designs/grpc-client.md §5）。数据面不经过 channel / subchannel 进程：调用方进程
自己 `gun:headers/data`，gun 的回复也直接发给调用方（`reply_to => self()`）。

流句柄是不可变 map（连接、gun 的 stream ref、方法、编解码器、钩子）；随消息变化的状态（拆帧
缓冲、已解出未取走的消息、响应头、结果、流控欠账、定时器）放在调用方的进程字典
`{bgc_call, StreamRef}` 里，所以句柄只能在创建它的进程里用。

- **接收背压**：gun 的 `flow` 按 DATA 帧计数（`gun_data_h` 每帧减 1），不是字节。开流时给
  `recv_window / 16 KiB` 帧（gun 缺省的最大帧 16 KiB），解出的消息都被取走（或缓冲里只有半条
  消息）时才 `gun:update_flow/3` 补回收到的帧数。对端最多比调用方多发约 `recv_window + HTTP/2
  流窗口` 字节。
- **发送背压（近似）**：`gun:data/4` 是 cast。每交给 gun `send_buffer` 字节做一次同步调用
  （`gun:stream_info/2`），保证 gun 的邮箱不会无限堆积；cow_http2_machine 里因对端窗口不足
  而排队的数据看不到，没有上限（精确方案留给 M11，见设计 §5）。
- **结束**：收到 trailers（或 Trailers-Only）、对端 RST_STREAM、连接断开、deadline、本地取消
  或本地出错时流结束，结果粘住：之后的 `recv` 先交出已解出的消息，再返回同一个结果。本地
  结束的流先 `gun:cancel` 再与 gun 同步一次并 `gun:flush/1`，不在调用方邮箱里留残余消息。
- 结束的流的状态只保留最近 32 个（之后句柄上的调用返回 `{error, closed}`）；unary 用完即删。
""".

-export([unary/4, open/3, send/3, close_send/1, recv/2, recv_all/2, cancel/1, headers/2, trailers/1,
         add_hooks/2, ctx/1]).

-export_type([stream/0]).

-opaque stream() :: #{'$bgc_stream' := true, owner := pid(), channel := term(), method := map(),
                      codec := module(), on_send := [fun((term()) -> term())],
                      on_recv := [fun((term()) -> term())], ctx := map(),
                      conn => pid(), ref => reference()}.

-define(KEY(R), {bgc_call, R}).
-define(DONE_KEY, bgc_call_done).
-define(KEEP_DONE, 32).
%% gun 收的最大 DATA 帧（max_frame_size_received 的缺省值）
-define(MAX_FRAME, 16384).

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
        {error, timeout} ->
            {error, #{status => internal, message => <<"unexpected local timeout">>}};
        {error, _} = E ->
            E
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
            #{codec := Codec, on_send := Hooks, method := Def, conn := C, ref := R} = S,
            Msg = lists:foldl(fun(F, M) -> F(M) end, Msg0, Hooks),
            Compress = case maps:get(compress, Opts, true) of
                           true -> maps:get(encoding, St);
                           false -> identity
                       end,
            case encode(Codec, Msg, Def, input) of
                {ok, Bin} ->
                    case bg_frame:encode(Bin, #{compress => Compress, max_send => maps:get(max_send, St)}) of
                        {ok, Frame} ->
                            ok = gun:data(C, R, nofin, Frame),
                            sync_if_needed(S, St, iolist_size(Frame));
                        {error, E} ->
                            abort(S, St, E),
                            {error, E}
                    end;
                {error, E} ->
                    abort(S, St, E),
                    {error, E}
            end
    end.

sync_if_needed(#{conn := C, ref := R} = S, #{unsynced := U, send_buffer := Max} = St, N) ->
    case U + N of
        T when T >= Max ->
            _ = gun:stream_info(C, R),
            put_st(S, St#{unsynced := 0});
        T ->
            put_st(S, St#{unsynced := T})
    end,
    ok.

-doc "关闭发送方向（END_STREAM）。重复调用无害。".
-spec close_send(stream()) -> ok.
close_send(S) ->
    owner(S),
    case get_st(S) of
        #{result := undefined, half_closed := false} = St ->
            #{conn := C, ref := R} = S,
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
            St1 = credit(S, St#{queue := Q}),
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

-doc "trailers（不等待）：流已正常结束时 `{ok, Md}`，失败时 `{error, E}`，还没结束 `{error, not_finished}`。".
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

setup(Channel, Def, Opts) ->
    case bgc_channel:config(Channel) of
        {ok, Cfg} ->
            case deadline(Opts) of
                {ok, Deadline} ->
                    Ctx = #{channel => Channel, deadline => Deadline,
                            metadata => maps:get(metadata, Opts, []),
                            compression => maps:get(compression, Opts, maps:get(compression, Cfg)),
                            wait_for_ready => maps:get(wait_for_ready, Opts, false)},
                    Info = Def#{method => maps:get(name, Def)},
                    {ok, Cfg#{codec => maps:get(codec, Opts, bg_codec_proto)}, Ctx, Info};
                error ->
                    {error, #{status => internal, message => <<"invalid deadline / timeout option">>}}
            end;
        error ->
            {error, #{status => unavailable, message => <<"no such channel">>}}
    end.

%% 调用参数里 timeout（相对毫秒）和 deadline（相对毫秒或 {abs, 单调毫秒}）取最早的；都没有就不限
deadline(Opts) ->
    try
        Ds = [case K of
                  timeout -> bg_timeout:deadline(V);
                  deadline when is_integer(V) -> bg_timeout:deadline(V);
                  deadline -> {abs, A} = V, A
              end || {K, V} <- maps:to_list(maps:with([timeout, deadline], Opts)), V =/= infinity],
        {ok, lists:min([infinity | Ds])}
    catch
        _:_ -> error
    end.

handle(Channel, Def, Ctx, Cfg) ->
    #{'$bgc_stream' => true, owner => self(), channel => Channel, method => Def,
      codec => maps:get(codec, Cfg), on_send => [], on_recv => [], ctx => Ctx}.

do_open(S, #{deadline := Deadline, wait_for_ready := WFR, channel := Channel} = Ctx, Cfg) ->
    case bg_timeout:remaining(Deadline) of
        0 ->
            {error, #{status => deadline_exceeded, message => <<"deadline exceeded before the call started">>}};
        _ ->
            case request_headers(S, Ctx, Cfg) of
                {ok, Hs, Enc} ->
                    case bgc_channel:pick(Channel, Deadline, WFR) of
                        {ok, Conn} -> start(S#{ctx := Ctx}, Conn, Hs, Enc, Cfg);
                        {error, _} = E -> E
                    end;
                {error, _} = E ->
                    E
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

start(#{method := #{path := Path} = Def, channel := Channel} = S0, Conn, Hs, Enc, Cfg) ->
    MRef = monitor(process, Conn),
    Flow = max(1, maps:get(recv_window, Cfg) div ?MAX_FRAME),
    R = gun:headers(Conn, <<"POST">>, Path, Hs, #{reply_to => self(), flow => Flow}),
    S = S0#{conn => Conn, ref => R},
    #{deadline := Deadline} = maps:get(ctx, S),
    TRef = case Deadline of
               infinity -> undefined;
               _ -> erlang:start_timer(bg_timeout:remaining(Deadline), self(), {bgc_deadline, R})
           end,
    Meta = #{channel => Channel, service => maps:get(service, Def), method => maps:get(name, Def)},
    T0 = bg_telemetry:start(bg_telemetry:client_rpc(), Meta),
    put_st(S, #{mref => MRef, tref => TRef, t0 => T0, meta => Meta,
                encoding => Enc, max_send => maps:get(max_send, Cfg), max_recv => maps:get(max_recv, Cfg),
                send_buffer => maps:get(send_buffer, Cfg), unsynced => 0,
                frame => undefined, queue => queue:new(), owed => 0,
                headers => undefined, headers_delivered => false, half_closed => false,
                result => undefined}),
    {ok, S}.

%%====================================================================
%% 接收

wait(#{conn := C, ref := R} = S, #{mref := M, tref := T} = St, Until) ->
    receive
        {gun_inform, C, R, _, _} -> St;
        {gun_response, C, R, IsFin, Status, Hs} -> on_response(S, St, IsFin, Status, Hs);
        {gun_data, C, R, IsFin, Data} -> on_data(S, St, IsFin, Data);
        {gun_trailers, C, R, Hs} -> on_trailers(S, St, Hs);
        {gun_error, C, R, Reason} -> finish(S, St, {error, stream_error(Reason)});
        {'DOWN', M, process, C, Reason} ->
            finish(S, St#{mref := undefined},
                   {error, #{status => unavailable,
                             message => iolist_to_binary(io_lib:format("connection closed: ~0p", [Reason]))}});
        {timeout, T, {bgc_deadline, R}} ->
            abort(S, St#{tref := undefined}, #{status => deadline_exceeded, message => <<"deadline exceeded">>})
    after left(Until) ->
        timeout
    end.

on_response(S, St, fin, Status, Hs) ->
    %% Trailers-Only（或非 200 且没有响应体）
    Res = case Status of
              200 -> bg_error:from_trailers(Hs, 200);
              _ -> bg_headers:parse_response(Status, Hs)
          end,
    finish(S, St#{headers := none, headers_delivered := true}, Res);
on_response(S, St, nofin, Status, Hs) ->
    case bg_headers:parse_response(Status, Hs) of
        {ok, #{encoding := Enc, metadata := Md}} ->
            put_st(S, St#{headers := Md,
                          frame := bg_frame:new(#{max_recv => maps:get(max_recv, St), encoding => Enc})});
        {error, E} ->
            abort(S, St, E)
    end.

on_data(S, #{frame := undefined} = St, _IsFin, _Data) ->
    abort(S, St, #{status => internal, message => <<"DATA before response headers">>});
on_data(S, #{frame := F0, queue := Q0, owed := Owed} = St0, IsFin, Data) ->
    case bg_frame:push(Data, F0) of
        {ok, Msgs, F} ->
            St = credit(S, St0#{frame := F, queue := queue:join(Q0, queue:from_list(Msgs)),
                                owed := Owed + 1}),
            case IsFin of
                nofin -> put_st(S, St);
                fin ->
                    %% 有 DATA 没有 trailers：缺 grpc-status
                    case bg_frame:finish(F) of
                        ok -> finish(S, St, bg_error:from_trailers([], 200));
                        {error, E} -> finish(S, St, {error, E})
                    end
            end;
        {error, E} ->
            abort(S, St0, E)
    end.

on_trailers(S, #{frame := F} = St, Hs) ->
    Res = case F =:= undefined orelse bg_frame:finish(F) of
              {error, _} = E -> E;
              _ -> bg_error:from_trailers(Hs, 200)
          end,
    finish(S, St, Res).

stream_error({stream_error, Code, _Human}) ->
    S = case bg_status:from_rst_stream(Code, server) of
            none -> internal;
            X -> X
        end,
    #{status => S, message => iolist_to_binary(io_lib:format("stream reset by server: ~ts", [Code]))};
stream_error({goaway, Code, _}) ->
    #{status => unavailable, message => iolist_to_binary(io_lib:format("connection is going away: ~0p", [Code]))};
stream_error(Reason) ->
    #{status => unavailable, message => iolist_to_binary(io_lib:format("stream failed: ~0p", [Reason]))}.

%% 已解出的消息都被取走时补回窗口（单位：帧）
credit(#{conn := C, ref := R}, #{owed := Owed, queue := Q, result := undefined} = St) when Owed > 0 ->
    case queue:is_empty(Q) of
        true ->
            ok = gun:update_flow(C, R, Owed),
            St#{owed := 0};
        false ->
            St
    end;
credit(_S, St) ->
    St.

%%====================================================================
%% 结束

%% 本地结束：取消对端的流再收尾
abort(#{conn := C, ref := R} = S, #{result := undefined} = St, E) ->
    ok = gun:cancel(C, R),
    St1 = finish(S, St, {error, E}),
    %% 与 gun 同步一次：取消之前它发来的消息都已在邮箱里，一并清掉
    _ = (catch gun:stream_info(C, R)),
    gun:flush(R),
    St1;
abort(_S, St, _E) ->
    St.

finish(#{ref := R} = S, #{mref := M, tref := T, t0 := T0, meta := Meta} = St, Result) ->
    _ = is_reference(M) andalso demonitor(M, [flush]),
    cancel_timer(T, R),
    Status = case Result of
                 {ok, _} -> ok;
                 {error, #{status := St0}} -> St0
             end,
    bg_telemetry:stop(bg_telemetry:client_rpc(), T0, Meta#{status => Status}),
    St1 = St#{result := Result, mref := undefined, tref := undefined, frame := undefined},
    put_st(S, St1),
    remember_done(R),
    St1.

cancel_timer(undefined, _R) -> ok;
cancel_timer(T, R) ->
    _ = erlang:cancel_timer(T),
    receive {timeout, T, {bgc_deadline, R}} -> ok after 0 -> ok end.

%% 结束的流只留最近 ?KEEP_DONE 个
remember_done(R) ->
    Done = [R | lists:delete(R, get_done())],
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

forget(#{ref := R} = S) ->
    case get_st(S) of
        #{result := undefined} = St -> abort(S, St, #{status => cancelled, message => <<"call abandoned">>});
        _ -> ok
    end,
    erase(?KEY(R)),
    put(?DONE_KEY, lists:delete(R, get_done())),
    ok.

%%====================================================================

get_st(#{ref := R}) -> get(?KEY(R));
get_st(_) -> undefined.

put_st(#{ref := R}, St) ->
    put(?KEY(R), St),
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
