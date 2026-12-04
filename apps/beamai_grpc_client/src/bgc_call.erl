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
- **发送背压**：每交给 gun `send_buffer` 字节做一次同步调用（`gun:stream_info/2`），保证 gun 的邮箱
  不会无限堆积；gun 在返回里给出 `local_buffer_size`（因 HTTP/2 流控还排在 gun 里、没写出 socket 的
  字节数，TTalkPro/gun 有）时，超过 `send_buffer` 就等它降下来（每 1～10 ms 重查）。等的时候照常处理到来的
  消息：别的 hedge 的响应、hedge 定时器、deadline、流结束都照常生效，调用结束就不再等。一条流在 gun 里最多
  积压约 2 × `send_buffer`。不给这个键的 gun 只做邮箱同步。与 grpc-go 一样，`send` 被对端的流控挡住时会一直
  等（没有 deadline 时可能是永远）：双向流里先发完再读、而服务端逐条回显的写法，发送量超过两边的窗口就会互相等。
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
- **hedging（A6）**：service config 的 `hedgingPolicy`（与 `retryPolicy` 互斥）。第一条立即发，
  之后每 `hedgingDelay` 再发一条，最多 `maxAttempts` 条同时在飞：
  - 每个 hedge 都是一条独立的流，请求头带 `grpc-previous-rpc-attempts`（累计的尝试数）；
  - 先发出去的消息缓存在调用级缓冲里（与重试共用），新起的 hedge 会重放（含 END_STREAM）；
    hedge 之后新发的消息会同时发给所有还在飞的 hedge；
  - 收到响应头即"提交"：调用以那条流为准，其余还没回来的 hedge 全部取消（RST_STREAM）；
  - Trailers-Only 的失败：状态在 `nonFatalStatusCodes` 里就只是这次尝试失败，调用继续等其它
    hedge；否则（致命状态）取消其余 hedge，错误直接返回；
  - 非致命失败的 trailers 带 `grpc-retry-pushback-ms`：合法值把下一条 hedge 改在这么多毫秒后发，
    负数或不合法则不再发新的 hedge（还在飞的照旧）；
  - retryThrottling 同样管着 hedge：令牌不够（<= 一半）就不再发新的 hedge；
  - 缓存超过 `retry_buffer_size` 即提交：留最早发出的那条尝试，其余取消；
  - 一时没有在飞的尝试（前面的都非致命失败了、下一条还没到点）时 `send` 只写进缓存，新的 hedge 重放；
  - 发 hedge 时不等连接：channel 不是 ready 就把这次 hedge 算作失败（计入 maxAttempts），到点再试下一条；
  - 透明重试换掉某一条 hedge 时选不到连接只结束这一条，不影响其它 hedge；
  - 所有尝试都失败且不会再有新的 hedge 时，返回最后一次的错误。
  - 限制：hedge 定时器发给调用方进程，只有调用方在 `recv` / `recv_all` / `headers` 里等待时才会发出新的
    hedge（unary 在收结果时等待，不受影响；client streaming 一直 `send` 不 `recv` 时，hedge 要到开始收时才发）。
- **GOAWAY**：gun 只在流上报（见 `bgc_subchannel`），这里看到就转告 subchannel。
- **结束**：收到 trailers（或 Trailers-Only）、RST_STREAM、连接断开、deadline、本地取消或本地出错
  （且不再重试）时调用结束，结果粘住：之后的 `recv` 先交出已解出的消息，再返回同一个结果。本地
  取消的流 `gun:cancel` 后与 gun 同步一次并 `gun:flush/1`，不在调用方邮箱里留残余消息。
- 结束的调用的状态只保留最近 32 个（之后句柄上的调用返回 `{error, closed}`）；unary 用完即删。

多个尝试同时在飞时，尝试级的状态（连接、gun 流、解帧缓冲、窗口欠账）按流的引用放在
`atts` map 里，调用级的状态（deadline 定时器、缓存、结果、策略、节流）照旧。
""".

-export([unary/4, open/3, send/3, close_send/1, recv/2, recv_all/2, cancel/1, headers/2, trailers/1,
         add_hooks/2, ctx/1]).

-export_type([stream/0]).

-opaque stream() :: #{'$bgc_stream' := true, id := reference(), owner := pid(), channel := term(),
                      method := map(), codec := module(), on_send := [fun((term()) -> term())],
                      on_recv := [fun((term()) -> term())], ctx := map()}.

-define(KEY(Id), {bgc_call, Id}).
%% binary logging 的调用状态（bg_binlog:call()）与 Trailers-Only 时记的对端地址，放在调用方进程字典里
-define(BL_KEY(Id), {bgc_binlog, Id}).
-define(BL_PEER(Id), {bgc_binlog_peer, Id}).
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
                            bl(S, fun(B) -> bg_binlog:message(B, client, Bin) end),
                            Frame = iolist_to_binary(Frame0),
                            case live_refs(St) of
                                [] ->
                                    send_buffered(S, St, Frame);
                                Refs ->
                                    %% hedge 时同时发给所有还在飞的尝试
                                    St1 = write_all(St, Refs, Frame),
                                    {St2, Due} = sync_all(St1, Refs, byte_size(Frame)),
                                    St3 = case buffer(Frame, St2) of
                                              #{committed := true} = B when not map_get(committed, St2) ->
                                                  commit_oldest(B);
                                              B ->
                                                  B
                                          end,
                                    put_st(S, St3),
                                    drain(S, Due, maps:get(send_buffer, St3), 1)
                            end;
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

%% 这一刻没有在飞的尝试（hedging：前面的都非致命失败了，下一条 hedge 还没到点）：只写进缓存，
%% 新的 hedge 会重放；缓存超限则再也没法重放，调用以最后的错误结束
send_buffered(S, St, Frame) ->
    case buffer(Frame, St) of
        #{committed := false} = St1 ->
            put_st(S, St1),
            ok;
        St1 ->
            E = case maps:get(last_error, St1) of
                    undefined -> #{status => unavailable, message => <<"retry buffer exceeded">>};
                    LE -> LE
                end,
            _ = finish(S, St1, {error, E}),
            {error, E}
    end.

%% 缓存超限而提交：hedging 时只留最早发出的那条尝试
commit_oldest(St) ->
    case maps:to_list(maps:get(atts, St)) of
        [] -> St;
        L ->
            [{Ref, _} | _] = lists:sort(fun({_, A}, {_, B}) -> maps:get(seq, A) =< maps:get(seq, B) end, L),
            cancel_hedge_timer(cancel_others(St, Ref))
    end.

%% 发给所有还在飞的尝试
write_all(St, Refs, Frame) ->
    lists:foldl(fun(Ref, Acc) ->
                    case att(Acc, Ref) of
                        undefined -> Acc;
                        A ->
                            _ = gun:data(maps:get(conn, A), Ref, nofin, Frame),
                            cz_sent(maps:get(sub_counter, A), 1),
                            Acc
                    end
                end, St, Refs).

%% 每条流各自记发送缓冲的欠账：到上限就要跟 gun 同步（drain/4），返回这些流
sync_all(St, Refs, N) ->
    Max = maps:get(send_buffer, St),
    lists:foldl(fun(Ref, {Acc, Due}) ->
                    case att(Acc, Ref) of
                        undefined -> {Acc, Due};
                        A ->
                            case maps:get(unsynced, A) + N of
                                U when U >= Max -> {set_att(Acc, Ref, unsynced, 0), [Ref | Due]};
                                U -> {set_att(Acc, Ref, unsynced, U), Due}
                            end
                    end
                end, {St, []}, Refs).

%% 跟 gun 同步：gun 的 stream_info 是同步调用，保证 gun 的邮箱不堆积；gun 给出 local_buffer_size
%% 时，还要等这条流在 gun 里排队的字节降到 Max 以下。等的时候照常处理到来的消息（wait/3）：
%% 别的 hedge 的响应、hedge 定时器、deadline、流结束都照常生效；调用结束或这次尝试没了就不再等。
%% 每 1～10 ms 重查一次（对端读走数据时没有消息通知调用方）。
drain(_S, [], _Max, _Delay) -> ok;
drain(S, Refs, Max, Delay) ->
    case get_st(S) of
        #{result := undefined} = St ->
            case [Ref || Ref <- Refs, queued_over(att(St, Ref), Ref, Max)] of
                [] -> ok;
                Due ->
                    pump(S, erlang:monotonic_time(millisecond) + Delay),
                    drain(S, Due, Max, min(Delay * 2, 10))
            end;
        _ ->
            ok
    end.

queued_over(undefined, _Ref, _Max) -> false;
queued_over(#{conn := Conn}, Ref, Max) ->
    case catch gun:stream_info(Conn, Ref) of
        {ok, #{local_buffer_size := B}} -> B > Max;
        _ -> false
    end.

%% 处理到 Until 为止到来的消息（调用结束就停）
pump(S, Until) ->
    case get_st(S) of
        #{result := undefined} = St ->
            case wait(S, St, Until) of
                timeout -> ok;
                _ -> pump(S, Until)
            end;
        _ ->
            ok
    end.

-doc "关闭发送方向（END_STREAM）。重复调用无害。".
-spec close_send(stream()) -> ok.
close_send(S) ->
    owner(S),
    case get_st(S) of
        #{result := undefined, half_closed := false} = St ->
            [begin
                 case att(St, Ref) of
                     undefined -> ok;
                     A -> _ = gun:data(maps:get(conn, A), Ref, fin, <<>>)
                 end
             end || Ref <- live_refs(St)],
            put_st(S, St#{half_closed := true}),
            bl(S, fun bg_binlog:half_close/1),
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
            St1 = credit_all(St#{queue := Q}),
            #{codec := Codec, method := Def, on_recv := Hooks} = S,
            case decode(Codec, Bin, Def) of
                {ok, Msg} ->
                    put_st(S, St1),
                    bl(S, fun(B) -> bg_binlog:message(B, server, Bin) end),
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
            %% 调用方主动取消只记 CANCEL，不再记 trailer
            bl_cancel(S),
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
                              policy => maps:get(retry, MC, undefined),
                              hedge => maps:get(hedge, MC, undefined)}, Ctx, Info};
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
    Cz = maps:get(calls, Cfg),
    bg_channelz:call_started(Cz),
    TRef = case Deadline of
               infinity -> undefined;
               _ -> erlang:start_timer(bg_timeout:remaining(Deadline), self(), {bgc_deadline, maps:get(id, S)})
           end,
    Policy = maps:get(policy, Cfg),
    Hedge = maps:get(hedge, Cfg),
    St0 = #{%% 调用级
            id => maps:get(id, S),
            tref => TRef, t0 => T0, meta => Meta, activity => Activity, hs => Hs, cz => Cz,
            encoding => Enc, max_send => maps:get(max_send, Cfg), max_recv => maps:get(max_recv, Cfg),
            send_buffer => maps:get(send_buffer, Cfg), recv_window => maps:get(recv_window, Cfg),
            retry_buffer => maps:get(retry_buffer, Cfg), policy => Policy, hedge => Hedge,
            throttle => maps:get(throttle, Cfg),
            attempts => 0, hedge_count => 0, policy_attempts => 1, transparent => 0,
            backoff => case Policy of undefined -> undefined; #{initial_backoff := I} -> I end,
            committed => false, buffer => [], buffer_size => 0, half_closed => false,
            headers => undefined, headers_delivered => false, queue => queue:new(), result => undefined,
            last_error => undefined, hedge_timer => undefined, hedge_frozen => false,
            %% 尝试级：按流的引用存
            atts => #{}, bad_conn => undefined},
    Started = start_attempt(S, St0, initial),
    bl_start(S, Started, Cfg),
    case Started of
        {ok, St} ->
            put_st(S, St),
            {ok, S};
        {error, E} ->
            _ = finish(S, St0, {error, E}),
            forget(S),
            {error, E}
    end.

%% 一次尝试：选连接、发请求头、重放缓存的消息。Kind：initial | hedge | retry
start_attempt(#{channel := Channel, method := #{path := Path},
                ctx := #{deadline := D, wait_for_ready := WFR}} = S,
              #{hs := Hs0, attempts := N, recv_window := Win, buffer := Buf, half_closed := HC,
                bad_conn := Bad} = St, Kind) ->
    case pick(Channel, D, WFR, Bad, Kind) of
        {ok, {Conn, Sub, Cnt}} ->
            MRef = monitor(process, Conn),
            Hs = case N of
                     0 -> Hs0;
                     _ -> Hs0 ++ [{<<"grpc-previous-rpc-attempts">>, integer_to_binary(N)}]
                 end,
            R = gun:headers(Conn, <<"POST">>, Path, Hs, #{reply_to => self(), flow => max(1, Win div ?MAX_FRAME)}),
            counters:add(Cnt, 1, 1),
            cz_attempt_started(Cnt, length(Buf)),
            [ok = gun:data(Conn, R, nofin, F) || F <- lists:reverse(Buf)],
            _ = HC andalso gun:data(Conn, R, fin, <<>>) =:= ok,
            A = #{conn => Conn, mref => MRef, sub => Sub, sub_counter => Cnt, seq => N,
                 frame => undefined, owed => 0, unsynced => 0},
            St1 = St#{atts := (maps:get(atts, St))#{R => A}, attempts => N + 1},
            St2 = case Kind of
                     hedge -> St1#{hedge_count => maps:get(hedge_count, St1) + 1};
                     _ -> St1
                 end,
            %% 透明重试换掉一条 hedge 时不动已经排好的 hedge 定时器
            {ok, case {Kind, maps:get(hedge_timer, St2)} of
                     {retry, T} when T =/= undefined -> St2;
                     _ -> schedule_hedge(S, St2)
                 end};
        {error, _} = E ->
            E
    end.

%% hedge 不等连接：channel 不是 ready 就算这次 hedge 失败（不然调用方进程卡在 pick 里，
%% 还在飞的尝试的回复没人处理）
pick(Channel, D, _WFR, Bad, hedge) ->
    case bgc_channel:state(Channel) of
        ready -> bgc_channel:pick(Channel, D, false, Bad);
        _ -> {error, #{status => unavailable, message => <<"no ready connection for a hedged attempt">>}}
    end;
pick(Channel, D, WFR, Bad, _Kind) ->
    bgc_channel:pick(Channel, D, WFR, Bad).

%% 结束一条尝试；cancel 时取消对端的流并清掉残余消息
end_attempt(undefined, St, _How) -> St;
end_attempt(Ref, #{atts := Atts} = St, How) ->
    case maps:get(Ref, Atts, undefined) of
        undefined ->
            St;
        A ->
            _ = is_reference(maps:get(mref, A)) andalso demonitor(maps:get(mref, A), [flush]),
            counters:sub(maps:get(sub_counter, A), 1, 1),
            cz_attempt_ended(maps:get(sub_counter, A), maps:get(ok, A, false), maps:get(eos, A, false)),
            case How of
                cancel ->
                    _ = (catch gun:cancel(maps:get(conn, A), Ref)),
                    _ = (catch gun:stream_info(maps:get(conn, A), Ref)),
                    _ = (catch gun:flush(Ref));
                done ->
                    ok
            end,
            St#{atts := maps:remove(Ref, Atts)}
    end.

%% 取消除 Ref 之外的所有尝试（提交之后调用）
cancel_others(St, Ref) ->
    lists:foldl(fun(R, Acc) when R =:= Ref -> Acc;
                   (R, Acc) -> end_attempt(R, Acc, cancel)
                end, St, live_refs(St)).

%%====================================================================
%% 尝试级的辅助

live_refs(#{atts := Atts}) -> maps:keys(Atts).

live_count(#{atts := Atts}) -> map_size(Atts).

att(#{atts := Atts}, Ref) -> maps:get(Ref, Atts, undefined).

set_att(#{atts := Atts} = St, Ref, K, V) ->
    case maps:get(Ref, Atts, undefined) of
        undefined -> St;
        A -> St#{atts := Atts#{Ref := A#{K => V}}}
    end.

%% 按监视引用找尝试（连接断了时用）
find_att(St, MRef) ->
    maps:fold(fun(Ref, A, Acc) ->
                      case maps:get(mref, A, undefined) of
                          MRef -> Ref;
                          _ -> Acc
                      end
              end, undefined, maps:get(atts, St)).

%%====================================================================
%% 接收

%% 处理一条消息；结果状态总是写回进程字典（headers_loop、recv 超时都只读进程字典）
wait(S, St, Until) ->
    case wait1(S, St, Until) of
        timeout -> timeout;
        St1 -> put_st(S, St1)
    end.

wait1(#{id := Id} = S, #{tref := T, atts := Atts} = St, Until) ->
    MRefs = maps:from_list([{maps:get(mref, A), true} || A <- maps:values(Atts)]),
    receive
        {gun_inform, _C, R, _, _} when is_map_key(R, Atts) -> St;
        {gun_response, _C, R, IsFin, Status, Hs} when is_map_key(R, Atts) ->
            on_response(S, eos(St, R, IsFin), R, IsFin, Status, Hs);
        {gun_data, _C, R, IsFin, Data} when is_map_key(R, Atts) ->
            on_data(S, eos(St, R, IsFin), R, IsFin, Data);
        {gun_trailers, _C, R, Hs} when is_map_key(R, Atts) ->
            on_trailers(S, eos(St, R, fin), R, Hs);
        {gun_error, _C, R, Reason} when is_map_key(R, Atts) ->
            on_stream_error(S, St, R, Reason);
        {timeout, _, {bgc_hedge, Id}} -> on_hedge(S, St);
        {timeout, T, {bgc_deadline, Id}} ->
            bl_cancel(S),
            abort(S, St#{tref := undefined}, #{status => deadline_exceeded, message => <<"deadline exceeded">>});
        {'DOWN', M, process, C, Reason} when is_map_key(M, MRefs) ->
            on_down(S, St, M, C, Reason)
    after left(Until) ->
        timeout
    end.

%% 响应头：Trailers-Only（fin）还是没有 body 的非 200
on_response(S, St, Ref, fin, Status, Hs) ->
    case att(St, Ref) of
        undefined ->
            St;
        A ->
            _ = get(?BL_KEY(maps:get(id, S))) =/= undefined
                andalso put(?BL_PEER(maps:get(id, S)), peer(maps:get(conn, A))),
            orca_record(S, A, Hs),
            case Status of
                200 -> attempt_result(S, St, Ref, bg_error:from_trailers(Hs, 200), Hs, done);
                _ -> attempt_result(S, St, Ref, bg_headers:parse_response(Status, Hs), Hs, done)
            end
    end;
%% 响应头：提交（拿到响应头就以这条流为准，其余 hedge 取消）
on_response(S, St, Ref, nofin, Status, Hs) ->
    case att(St, Ref) of
        undefined ->
            St;
        A ->
            case bg_headers:parse_response(Status, Hs) of
                {ok, #{encoding := Enc, metadata := Md}} ->
                    bl(S, fun(B) -> bg_binlog:server_header(B, Md, peer(maps:get(conn, A))) end),
                    St1 = commit(St, Ref, Md),
                    St2 = set_att(St1, Ref, frame,
                                  bg_frame:new(#{max_recv => maps:get(max_recv, St1), encoding => Enc})),
                    put_st(S, St2);
                {error, E} ->
                    attempt_failed(S, St, Ref, E, pushback(Hs), cancel)
            end
    end.

%% 这次尝试的结果（Trailers-Only 或 trailers）
attempt_result(S, St, Ref, {ok, Md}, _Hs, How) ->
    finish(S, end_attempt(Ref, mark_ok({ok, Md}, St#{headers := none, headers_delivered := true}, Ref), How),
           {ok, Md});
attempt_result(S, St, Ref, {error, E}, Hs, How) ->
    attempt_failed(S, St, Ref, E, pushback(Hs), How).

on_data(S, St, Ref, IsFin, Data) ->
    case att(St, Ref) of
        undefined ->
            St;
        #{frame := undefined} ->
            abort(S, St, #{status => internal, message => <<"DATA before response headers">>});
        #{frame := F0, owed := Owed} ->
            case bg_frame:push(Data, F0) of
                {ok, Msgs, F} ->
                    St1 = set_att(St, Ref, frame, F),
                    St2 = set_att(St1, Ref, owed, Owed + 1),
                    cz_received(maps:get(sub_counter, att(St, Ref)), length(Msgs)),
                    St3 = St2#{queue => queue:join(maps:get(queue, St2), queue:from_list(Msgs))},
                    St4 = credit(St3, Ref),
                    case IsFin of
                        nofin -> put_st(S, St4);
                        fin ->
                            %% 有 DATA 没有 trailers：缺 grpc-status
                            Res = case bg_frame:finish(F) of
                                      ok -> bg_error:from_trailers([], 200);
                                      {error, E} -> {error, E}
                                  end,
                            finish(S, end_attempt(Ref, mark_ok(Res, St4, Ref), done), Res)
                    end;
                {error, E} ->
                    abort(S, St, E)
            end
    end.

on_trailers(S, St, Ref, Hs) ->
    case att(St, Ref) of
        undefined ->
            St;
        #{frame := F} = A ->
            orca_record(S, A, Hs),
            Res = case F =:= undefined orelse bg_frame:finish(F) of
                      {error, _} = E -> E;
                      _ -> bg_error:from_trailers(Hs, 200)
                  end,
            finish(S, end_attempt(Ref, mark_ok(Res, St, Ref), done), Res)
    end.

on_stream_error(S, St, Ref, Reason) ->
    case att(St, Ref) of
        undefined ->
            St;
        #{conn := C, sub := Sub} ->
            case Reason of
                closing ->
                    bgc_subchannel:goaway(Sub, C, undefined),
                    transparent(S, St#{bad_conn := C}, Ref,
                                #{status => unavailable, message => <<"connection is closing">>});
                {goaway, Code, _} ->
                    bgc_subchannel:goaway(Sub, C, Code),
                    transparent(S, St#{bad_conn := C}, Ref,
                                #{status => unavailable,
                                 message => iolist_to_binary(
                                            io_lib:format("connection is going away: ~0p", [Code]))});
                {stream_error, refused_stream, _} ->
                    transparent(S, St, Ref, #{status => unavailable, message => <<"stream refused by server">>});
                {stream_error, Code, _} ->
                    St1 = case bg_status:from_rst_stream(Code, server) of
                              none -> internal;
                              X -> X
                          end,
                    attempt_failed(S, St, Ref, #{status => St1, message => iolist_to_binary(
                                                                        io_lib:format("stream reset by server: ~ts", [Code]))},
                                   undefined, done);
                _ ->
                    attempt_failed(S, St, Ref, #{status => unavailable,
                                                message => iolist_to_binary(
                                                           io_lib:format("stream failed: ~0p", [Reason]))},
                                   undefined, done)
            end
    end.

%% 连接没了
on_down(S, St, M, C, Reason) ->
    case find_att(St, M) of
        undefined ->
            St;
        Ref ->
            case Reason of
                noproc ->
                    transparent(S, St#{bad_conn := C}, Ref,
                                #{status => unavailable, message => <<"connection closed: noproc">>});
                _ ->
                    attempt_failed(S, St, Ref,
                                   #{status => unavailable,
                                     message => iolist_to_binary(
                                                io_lib:format("connection closed: ~0p", [Reason]))},
                                   undefined, done)
            end
    end.

%% 已解出的消息都被取走时补回窗口（单位：帧）
credit_all(St) ->
    lists:foldl(fun(Ref, Acc) -> credit(Acc, Ref) end, St, live_refs(St)).

credit(St, Ref) ->
    case att(St, Ref) of
        undefined ->
            St;
        #{owed := Owed} = A ->
            case Owed > 0 andalso queue:is_empty(maps:get(queue, St)) of
                true ->
                    ok = gun:update_flow(maps:get(conn, A), Ref, Owed),
                    set_att(St, Ref, owed, 0);
                false ->
                    St
            end
    end.


%%====================================================================
%% 重试

%% 确定没被处理过：不计次数，立刻再试
transparent(S, #{committed := false, transparent := N} = St, Ref, _E) when N < ?MAX_TRANSPARENT ->
    retry_after(S, end_attempt(Ref, St#{transparent := N + 1}, done), 0);
transparent(S, St, Ref, E) ->
    attempt_failed(S, St, Ref, E, undefined, done).

%% 一次尝试失败：按 retryPolicy / hedgingPolicy 决定重试、继续还是结束
attempt_failed(S, St0, Ref, #{status := Status} = E, Pushback, How) ->
    St = end_attempt(Ref, St0, How),
    case maps:get(result, St) of
        undefined ->
            St1 = St#{last_error => E},
            throttle_failure(Status, St1),
            case maps:get(policy, St1) of
                undefined ->
                    case maps:get(hedge, St1) of
                        undefined -> finish(S, St1, {error, E});
                        _ -> hedge_failed(S, St1, Status, E, Pushback)
                    end;
                _ ->
                    case retry_delay(Status, Pushback, St1) of
                        {retry, Delay, St2} ->
                            %% 这次 Trailers-Only 的 peer 不属于最终结果
                            _ = erase(?BL_PEER(maps:get(id, S))),
                            retry_after(S, St2#{policy_attempts => maps:get(policy_attempts, St2) + 1}, Delay);
                        no ->
                            finish(S, St1, {error, E})
                    end
            end;
        _ ->
            St
    end.

%% hedging：这次尝试失败（非致命）就继续等其它 hedge；不会再有 hedge 了才结束。
%% pushback（A6）：合法值把下一条 hedge 改在这么多毫秒后发；负数或不合法则不再发新的 hedge
hedge_failed(S, St, Status, E, Pushback) ->
    case non_fatal(Status, St) of
        true ->
            St1 = case Pushback of
                      undefined -> St;
                      stop -> freeze_hedging(St);
                      {ok, Ms} -> hedge_after(S, St, Ms)
                  end,
            hedge_settle(S, St1, E);
        false ->
            finish(S, St, {error, E})
    end.

%% 还有在飞的尝试就接着等；没有了但还能发 hedge 就确保定时器在走；否则以 E 结束
hedge_settle(S, St, E) ->
    case live_count(St) > 0 of
        true -> St;
        false ->
            case can_hedge(St) of
                true when map_get(hedge_timer, St) =:= undefined -> schedule_hedge(S, St);
                true -> St;
                false -> finish(S, St, {error, E})
            end
    end.

%% 不再发新的 hedge
freeze_hedging(St) ->
    (cancel_hedge_timer(St))#{hedge_frozen := true}.

%% Ms 毫秒后发下一条 hedge
hedge_after(#{id := Id}, St, Ms) ->
    case can_hedge(St) of
        true ->
            St1 = cancel_hedge_timer(St),
            St1#{hedge_timer := erlang:start_timer(Ms, self(), {bgc_hedge, Id})};
        false ->
            St
    end.

non_fatal(Status, #{hedge := #{codes := Codes}}) -> lists:member(Status, Codes);
non_fatal(_Status, _St) -> false.

%% 还能不能再发一条 hedge
can_hedge(#{committed := true}) -> false;
can_hedge(#{hedge_frozen := true}) -> false;
can_hedge(#{hedge := #{max_attempts := Max}, hedge_count := N}) -> N < Max - 1;
can_hedge(_St) -> false.

%% 提交：拿到响应头就以这条流为准，其余还没回来的 hedge 取消
commit(St, Ref, Md) ->
    St1 = St#{headers := Md, committed => true, buffer => [], buffer_size => 0},
    St2 = cancel_others(St1, Ref),
    cancel_hedge_timer(St2).

%% 定时发下一条 hedge
schedule_hedge(#{id := Id}, St) ->
    St1 = cancel_hedge_timer(St),
    case maps:get(hedge, St1) of
        undefined ->
            St1;
        #{max_attempts := Max, delay := Delay} ->
            case maps:get(hedge_count, St1) < Max - 1 andalso not maps:get(committed, St1)
                andalso not maps:get(hedge_frozen, St1) of
                true ->
                    T = erlang:start_timer(Delay, self(), {bgc_hedge, Id}),
                    St1#{hedge_timer => T};
                false ->
                    St1
            end
    end.

%% hedge 定时器到点：发下一条
on_hedge(S, St) ->
    St1 = St#{hedge_timer := undefined},
    case maps:get(hedge, St1) =/= undefined andalso maps:get(result, St1) =:= undefined
        andalso can_hedge(St1) of
        false ->
            St1;
        true ->
            case throttle_ok(St1) of
                false ->
                    %% 节流：不再发新的 hedge；没有别的尝试了就结束
                    hedge_settle(S, freeze_hedging(St1), hedge_throttled(St1));
                true ->
                    case start_attempt(S, St1, hedge) of
                        {ok, St2} ->
                            St2;
                        {error, E} ->
                            %% 选不到连接：这次 hedge 算失败，到点再发下一条
                            St2 = St1#{hedge_count := maps:get(hedge_count, St1) + 1, last_error := E},
                            hedge_settle(S, schedule_hedge(S, St2), E)
                    end
            end
    end.

hedge_throttled(#{last_error := E}) when E =/= undefined -> E;
hedge_throttled(_St) -> #{status => unavailable, message => <<"hedging throttled">>}.

cancel_hedge_timer(#{hedge_timer := undefined} = St) -> St;
cancel_hedge_timer(#{hedge_timer := T, id := Id} = St) ->
    _ = erlang:cancel_timer(T),
    receive {timeout, T, {bgc_hedge, Id}} -> ok after 0 -> ok end,
    St#{hedge_timer := undefined}.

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
            finish(S, St#{tref := undefined},
                   {error, #{status => deadline_exceeded, message => <<"deadline exceeded">>}});
        ok ->
            case start_attempt(S, St, retry) of
                {ok, St1} -> put_st(S, St1);
                {error, E} ->
                    case maps:get(hedge, St) of
                        %% hedging：只结束被透明重试的这一条，其它 hedge 照旧
                        #{} -> hedge_settle(S, St#{last_error := E}, E);
                        undefined -> finish(S, St, {error, E})
                    end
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
throttle_failure(Status, St) ->
    case throttled_codes(St) of
        [] -> ok;
        Codes ->
            case lists:member(Status, Codes) of
                true -> bounded_add(maps:get(tokens, maps:get(throttle, St)), -1000, 0, infinity);
                false -> ok
            end
    end.

%% 计入节流的状态：retryPolicy 的可重试状态 ∪ hedgingPolicy 的非致命状态
throttled_codes(#{policy := #{codes := Codes}}) -> Codes;
throttled_codes(#{hedge := #{codes := Codes}}) -> Codes;
throttled_codes(_St) -> [].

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
    finish(S, St, {error, E});
abort(_S, St, _E) ->
    St.

finish(S, #{result := undefined, tref := T, t0 := T0, meta := Meta, activity := A} = St0, Result) ->
    St = cancel_all(St0),
    cancel_timer(T, maps:get(id, S)),
    cancel_hedge_timer(St),
    counters:sub(A, 1, 1),
    Status = case Result of
                 {ok, _} -> throttle_success(St), ok;
                 {error, #{status := St1}} -> St1
             end,
    bg_telemetry:stop(bg_telemetry:client_rpc(), T0, Meta#{status => Status}),
    bg_channelz:call_ended(maps:get(cz, St0), Status =:= ok),
    bl_trailer(S, St0, Result),
    St2 = St#{result => Result, tref => undefined, buffer => [], buffer_size => 0},
    put_st(S, St2),
    remember_done(maps:get(id, S)),
    St2;
finish(_S, St, _Result) ->
    St.

%% 取消所有还在飞的尝试
cancel_all(St) ->
    lists:foldl(fun(Ref, Acc) -> end_attempt(Ref, Acc, cancel) end, St, live_refs(St)).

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

%%--------------------------------------------------------------------
%% channelz（designs/channelz.md）：subchannel 的 Counter 里按尝试计（下标见 bgc_subchannel）

cz_attempt_started(C, Replayed) ->
    Now = bg_channelz:now_ns(),
    counters:add(C, 2, 1),
    counters:put(C, 5, Now),
    counters:add(C, 6, 1),
    counters:put(C, 11, Now),
    _ = Replayed > 0 andalso cz_sent(C, Replayed) =:= ok,
    ok.

%% 调用（3/4）按 gRPC 状态算；socket 上的流（7/8）按 A14 的定义：收到了 END_STREAM 就算成功
cz_attempt_ended(C, Ok, Eos) ->
    counters:add(C, case Ok of true -> 3; false -> 4 end, 1),
    counters:add(C, case Eos of true -> 7; false -> 8 end, 1).

%% 记下这次尝试收到了 END_STREAM（channelz）
eos(St, Ref, fin) -> set_att(St, Ref, eos, true);
eos(St, _Ref, nofin) -> St.

cz_sent(C, N) ->
    counters:add(C, 9, N),
    counters:put(C, 12, bg_channelz:now_ns()).

cz_received(_C, 0) -> ok;
cz_received(C, N) ->
    counters:add(C, 10, N),
    counters:put(C, 13, bg_channelz:now_ns()).

%% ORCA（designs/orca.md）：策略要每个调用的负载报告时，把 trailers 里的报告记到这次尝试的 subchannel。
%% Hs 是 wire 上的头（-bin 还是 base64），先转成 metadata
orca_record(#{channel := Ch}, #{sub_counter := C}, Hs) ->
    case bgc_channel:lookup(Ch) of
        {ok, #{orca := per_call}} ->
            case bg_orca:from_trailers(bg_metadata:from_headers(Hs)) of
                {ok, R} -> bgc_orca:record(C, R);
                none -> ok
            end;
        _ -> ok
    end.

%% 这条尝试以 OK 结束（end_attempt 据此计 succeeded / failed）
mark_ok({ok, _}, St, Ref) ->
    case att(St, Ref) of
        undefined -> St;
        _ -> set_att(St, Ref, ok, true)
    end;
mark_ok(_, St, _Ref) -> St.

%%--------------------------------------------------------------------
%% binary logging（designs/binlog.md）：在调用层记录，重试 / hedging 的尝试看不到

bl(#{id := Id}, F) ->
    case get(?BL_KEY(Id)) of
        undefined -> ok;
        B -> put(?BL_KEY(Id), F(B)), ok
    end.

%% CLIENT_HEADER：开流时（连接选好之后，authority 取自连接）
bl_start(#{id := Id, method := #{path := Path}, ctx := #{metadata := Md, deadline := D}}, Started, Cfg) ->
    case bg_binlog:new_call(maps:get(binary_log, Cfg, undefined), client, Path) of
        undefined -> ok;
        B0 ->
            Auth = case Started of
                       {ok, #{atts := Atts}} when map_size(Atts) > 0 ->
                           authority(maps:get(conn, hd(maps:values(Atts))));
                       _ -> undefined
                   end,
            Remaining = case D of
                            infinity -> undefined;
                            _ -> bg_timeout:remaining(D)
                        end,
            put(?BL_KEY(Id), bg_binlog:client_header(B0, Md, Path, Auth, Remaining, undefined)),
            ok
    end.

%% 本地结束的调用（取消、deadline、放弃）：只记 CANCEL，不记服务端没发过的 trailer（与 grpc-go 一致）
bl_cancel(#{id := Id}) ->
    _ = bg_binlog:cancel(erase(?BL_KEY(Id))),
    _ = erase(?BL_PEER(Id)),
    ok.

%% 已收到、还没交给调用方的消息先记上（交出时 BL_KEY 已经没了），再记 trailer
bl_trailer(#{id := Id}, St, Result) ->
    case erase(?BL_KEY(Id)) of
        undefined ->
            _ = erase(?BL_PEER(Id)),
            ok;
        B0 ->
            Peer = erase(?BL_PEER(Id)),
            B = lists:foldl(fun(Bin, Acc) -> bg_binlog:message(Acc, server, Bin) end, B0,
                            queue:to_list(maps:get(queue, St, queue:new()))),
            _ = case Result of
                    {ok, Md} -> bg_binlog:trailer(B, ok, undefined, undefined, Md, Peer);
                    {error, E} ->
                        Msg = unicode:characters_to_binary(maps:get(message, E, <<>>)),
                        bg_binlog:trailer(B, maps:get(status, E), Msg, bg_error:status_details(E),
                                          maps:get(trailers, E, []), Peer)
                end,
            ok
    end.

%% 只在记录时查（gun:info 是一次同步调用）
peer(Conn) ->
    try gun:info(Conn) of
        #{socket := Sock, transport := tcp} -> ok_peer(inet:peername(Sock));
        #{socket := Sock, transport := tls} -> ok_peer(ssl:peername(Sock))
    catch _:_ -> undefined
    end.

ok_peer({ok, P}) -> P;
ok_peer(_) -> undefined.

authority(Conn) ->
    try gun:info(Conn) of
        #{origin_host := H, origin_port := P} ->
            Host = case H of
                       _ when is_tuple(H) -> list_to_binary(inet:ntoa(H));
                       _ when is_atom(H) -> atom_to_binary(H);
                       _ -> unicode:characters_to_binary(H)
                   end,
            <<Host/binary, ":", (integer_to_binary(P))/binary>>
    catch _:_ -> undefined
    end.

forget(#{id := Id} = S) ->
    case get_st(S) of
        #{result := undefined} = St ->
            bl_cancel(S),
            abort(S, St, #{status => cancelled, message => <<"call abandoned">>});
        _ -> ok
    end,
    erase(?KEY(Id)),
    erase(?BL_KEY(Id)),
    erase(?BL_PEER(Id)),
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
