-module(bgs_ctx).
-moduledoc """
一次 RPC 的上下文（grpc-server.md §4），在 handler 进程里使用：读 deadline、peer、请求
metadata、方法信息；unary 时设置响应头 / trailers 的 metadata 和响应压缩算法（随返回值
`{ok, Resp, Ctx}` 带回）。流式调用的响应头 / trailers 用 `bgs_stream_ref`。
""".

-export([deadline/1, remaining/1, metadata/1, peer/1, cert/1, method/1, server/1, services/1, user_agent/1,
         set_headers/2, headers/1, set_trailers/2, trailers/1,
         set_compression/2, compression/1, cancelled/1, request_compressed/1]).

-export_type([t/0]).

-opaque t() :: #{deadline := beamai_grpc:deadline(), metadata := beamai_grpc:metadata(),
                 peer := {inet:ip_address(), inet:port_number()}, cert := binary() | undefined,
                 method := beamai_grpc:method_info(), server := atom(), services := [binary()],
                 user_agent := binary() | undefined,
                 resp_headers := beamai_grpc:metadata(), resp_trailers := beamai_grpc:metadata(),
                 compression := binary(), accept := [binary()], ref := reference()}.

-spec deadline(t()) -> beamai_grpc:deadline().
deadline(#{deadline := D}) -> D.

-doc "剩余毫秒，或 `infinity`。".
-spec remaining(t()) -> non_neg_integer() | infinity.
remaining(#{deadline := D}) -> bg_timeout:remaining(D).

-doc "请求 metadata（`-bin` 值已解码）。".
-spec metadata(t()) -> beamai_grpc:metadata().
metadata(#{metadata := M}) -> M.

-spec peer(t()) -> {inet:ip_address(), inet:port_number()}.
peer(#{peer := P}) -> P.

-doc "TLS 客户端证书（DER），没有时 `undefined`。".
-spec cert(t()) -> binary() | undefined.
cert(#{cert := C}) -> C.

-spec method(t()) -> beamai_grpc:method_info().
method(#{method := M}) -> M.

-spec server(t()) -> atom().
server(#{server := S}) -> S.

-doc "（最近一条）请求消息在线上是否压缩过；unary 就是那唯一一条。".
-spec request_compressed(t()) -> boolean().
request_compressed(#{ref := Ref}) -> get({bgs_compressed, Ref}) =:= true.

-doc "这个 server 注册的全部服务名（排好序）。".
-spec services(t()) -> [binary()].
services(#{services := S}) -> S.

-spec user_agent(t()) -> binary() | undefined.
user_agent(#{user_agent := U}) -> U.

-doc "响应头里的自定义 metadata（unary；替换之前设置的）。".
-spec set_headers(t(), beamai_grpc:metadata()) -> t().
set_headers(Ctx, Md) -> ok = bg_metadata:validate(Md), Ctx#{resp_headers := Md}.

-spec headers(t()) -> beamai_grpc:metadata().
headers(#{resp_headers := Md}) -> Md.

-doc "trailers 里的自定义 metadata（unary；替换之前设置的）。".
-spec set_trailers(t(), beamai_grpc:metadata()) -> t().
set_trailers(Ctx, Md) -> ok = bg_metadata:validate(Md), Ctx#{resp_trailers := Md}.

-spec trailers(t()) -> beamai_grpc:metadata().
trailers(#{resp_trailers := Md}) -> Md.

-doc "本次响应用的压缩算法；客户端没在 `grpc-accept-encoding` 里列出时退回 identity。".
-spec set_compression(t(), binary() | identity) -> t().
set_compression(#{accept := Accept} = Ctx, Alg) ->
    Ctx#{compression := bg_compress:choose(Alg, Accept)}.

-spec compression(t()) -> binary().
compression(#{compression := C}) -> C.

-doc """
是否已被取消（非阻塞）。调用被取消时 handler 进程会被结束；只有 trap_exit 的 handler
才有机会看到取消通知，这里检查的就是那条通知。
""".
-spec cancelled(t()) -> boolean().
cancelled(#{ref := Ref}) ->
    receive
        {bgs, Ref, cancel} = M -> self() ! M, true
    after 0 -> false
    end.
