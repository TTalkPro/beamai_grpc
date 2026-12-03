-module(bgs_stream_ref).
-moduledoc """
流式调用的流句柄（grpc-server.md §4），只在 handler 进程里有效。

- `recv/1,2`：拉模式取下一条请求消息（解码好的）；每取一条就告诉连接进程消费了多少，
  连接进程据此补 HTTP/2 接收窗口——handler 不取，对端就被流控顶住；
- `send/2,3`：编码、按需压缩、组帧后交给连接进程，**阻塞到连接进程确认**；连接进程的
  发送缓冲满（cowboy 的 `stream_buffer_full` / `connection_buffer_full` 告警）时不确认，
  于是 handler 自然被顶住；
- `send_headers/2`：先发响应头（只能一次；不调用时第一条消息前自动发）；
- `set_trailers/2`：trailers 里的自定义 metadata；
- 拦截器可以用 `add_hooks/2` 挂 `on_send` / `on_recv`，每条消息都会经过（§6）。

压缩算法要在第一条消息（或 `send_headers/2`）之前用 `set_compression/2` 定下，之后改无效。
""".

-export([recv/1, recv/2, last_compressed/1, send/2, send/3, send_headers/2, set_trailers/2, ctx/1,
         set_compression/2, add_hooks/2]).
-export([new/2]).

-export_type([t/0]).

-opaque t() :: #{conn := pid(), sid := term(), ref := reference(), ctx := bgs_ctx:t(),
                 codec := module(), in := bg_codec:ctx(), out := bg_codec:ctx(),
                 max_send := non_neg_integer() | infinity,
                 on_send := [fun((term()) -> term())], on_recv := [fun((term()) -> term())]}.

-doc false.
-spec new(map(), bgs_ctx:t()) -> t().
new(#{conn := Conn, sid := Sid, ref := Ref, codec := Codec, entry := Entry, max_send := MaxSend}, Ctx) ->
    #{pb_module := Pb, input := In, output := Out} = Entry,
    #{conn => Conn, sid => Sid, ref => Ref, ctx => Ctx, codec => Codec,
      in => #{type => In, pb_module => Pb}, out => #{type => Out, pb_module => Pb},
      max_send => MaxSend, on_send => [], on_recv => []}.

-spec recv(t()) -> {ok, term(), t()} | eos | {error, cancelled | beamai_grpc:grpc_error()}.
recv(S) -> recv(S, infinity).

-doc "取下一条消息；Timeout 到了返回 `{error, timeout}`（调用本身不受影响）。".
-spec recv(t(), timeout()) ->
    {ok, term(), t()} | eos | {error, cancelled | timeout | beamai_grpc:grpc_error()}.
recv(#{ref := Ref} = S, Timeout) ->
    case get({bgs_eos, Ref}) of
        true -> eos;
        undefined -> do_recv(S, Timeout)
    end.

do_recv(#{ref := Ref, codec := Codec, in := In, on_recv := Hooks} = S, Timeout) ->
    receive
        {bgs, Ref, {msg, Bin, Compressed}} ->
            put({bgs_compressed, Ref}, Compressed),
            cmd(S, {ack, byte_size(Bin)}),
            case bg_codec:decode(Codec, Bin, In) of
                {ok, Msg} -> {ok, lists:foldl(fun(H, M) -> H(M) end, Msg, Hooks), S};
                {error, E} -> {error, E}
            end;
        {bgs, Ref, eos} ->
            put({bgs_eos, Ref}, true),
            eos;
        {bgs, Ref, cancel} = C ->
            self() ! C,
            {error, cancelled}
    after Timeout ->
        {error, timeout}
    end.

-doc "上一条 `recv` 到的消息在线上是否压缩过（压缩标志为 1）。".
-spec last_compressed(t()) -> boolean().
last_compressed(#{ctx := Ctx}) -> bgs_ctx:request_compressed(Ctx).

-spec send(t(), term()) -> ok | {error, cancelled | beamai_grpc:grpc_error()}.
send(S, Msg) -> send(S, Msg, #{}).

-doc "发一条消息。`#{compress => false}` 时这条不压缩。".
-spec send(t(), term(), #{compress => boolean()}) -> ok | {error, cancelled | beamai_grpc:grpc_error()}.
send(#{codec := Codec, out := Out, on_send := Hooks, max_send := Max, ref := Ref} = S, Msg0, Opts) ->
    Msg = lists:foldl(fun(H, M) -> H(M) end, Msg0, Hooks),
    Enc = encoding(S),
    case bg_codec:encode(Codec, Msg, Out) of
        {ok, Bin} ->
            Alg = case maps:get(compress, Opts, true) of true -> Enc; false -> identity end,
            case bg_frame:encode(Bin, #{compress => Alg, max_send => Max}) of
                {ok, Frame} ->
                    cmd(S, {send, Frame, Enc}),
                    receive
                        {bgs, Ref, send_ack} -> ok;
                        {bgs, Ref, cancel} = C -> self() ! C, {error, cancelled}
                    end;
                {error, E} -> {error, E}
            end;
        {error, E} -> {error, E}
    end.

-doc "发响应头（带自定义 metadata）。只有第一次有效。".
-spec send_headers(t(), beamai_grpc:metadata()) -> ok.
send_headers(S, Md) ->
    ok = bg_metadata:validate(Md),
    cmd(S, {headers, Md, encoding(S)}).

-spec set_trailers(t(), beamai_grpc:metadata()) -> t().
set_trailers(S, Md) ->
    ok = bg_metadata:validate(Md),
    cmd(S, {trailers, Md}),
    S.

-spec ctx(t()) -> bgs_ctx:t().
ctx(#{ctx := Ctx}) -> Ctx.

-spec set_compression(t(), binary() | identity) -> t().
set_compression(#{ctx := Ctx} = S, Alg) -> S#{ctx := bgs_ctx:set_compression(Ctx, Alg)}.

-doc "挂消息钩子：`on_send` 在编码前、`on_recv` 在解码后，按挂上的顺序调用。".
-spec add_hooks(t(), #{on_send => fun((term()) -> term()), on_recv => fun((term()) -> term())}) -> t().
add_hooks(#{on_send := Ss, on_recv := Rs} = S, Hooks) ->
    S#{on_send := Ss ++ [F || {on_send, F} <- maps:to_list(Hooks)],
       on_recv := Rs ++ [F || {on_recv, F} <- maps:to_list(Hooks)]}.

%% 第一次发出（头或消息）时定下的算法，之后不再变
encoding(#{ref := Ref, ctx := Ctx}) ->
    case get({bgs_encoding, Ref}) of
        undefined ->
            E = bgs_ctx:compression(Ctx),
            put({bgs_encoding, Ref}, E),
            E;
        E -> E
    end.

cmd(#{conn := Conn, sid := Sid}, Cmd) ->
    Conn ! {{Conn, Sid}, {bgs, Cmd}},
    ok.
