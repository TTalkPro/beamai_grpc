-module(bgs_web).
-moduledoc """
grpc-web 服务端支持（PROTOCOL-WEB.md）。

与原生 gRPC 的差别只有三处：

- content-type：`application/grpc-web[+proto|+json]`（二进制）或
  `application/grpc-web-text[+proto|+json]`（base64）；
- 不需要 `te: trailers` 头；
- trailers 不走 HTTP/2 trailers，而是作为响应体的最后一个帧（首字节最高位为 1），
  帧内容是 HTTP/1 头块（`key: value\r\n`，小写名）。

请求体的帧格式与 gRPC 一样（1 字节标志 + 4 字节长度 + 消息）。text 模式下 body 做 base64：

- 响应方向每个帧单独编码、各自补 padding（PROTOCOL-WEB.md 允许，Envoy 也这样做），每条消息发出去
  就能被浏览器解开，不会有字节留到下一帧；
- 请求方向按 4 个字符一组增量解码，容忍分组落在两个 TCP 段之间、中间夹着 padding；不合法的
  base64 返回错误（调用以 `internal` 结束），不让流处理器崩溃。

HTTP/1.1 上浏览器会带一些与调用无关的头（`origin`、`referer`、`accept*`、`sec-fetch-*` 等），
`request_headers/2` 把它们去掉，不进 metadata，也不算进请求头大小上限。
""".

-export([content_type/1, response_headers/2, request_headers/2, trailer_frame/1,
         encode_text/1, decode/2, decode_finish/1, cors_headers/1, cors_headers/2]).

-export_type([info/0]).

-type mode() :: binary | text.
-type info() :: #{subtype := binary(), mode := mode()}.

-doc "content-type → grpc-web 参数；不是 grpc-web 时 `error`（`application/grpc-web` 默认 proto）.".
-spec content_type(binary() | undefined) -> {ok, info()} | error.
content_type(undefined) -> error;
content_type(CT) ->
    [Main | _] = binary:split(CT, <<";">>),
    case string:lowercase(bg_metadata:trim(Main)) of
        <<"application/grpc-web">> -> {ok, #{subtype => <<"proto">>, mode => binary}};
        <<"application/grpc-web+proto">> -> {ok, #{subtype => <<"proto">>, mode => binary}};
        <<"application/grpc-web+json">> -> {ok, #{subtype => <<"json">>, mode => binary}};
        <<"application/grpc-web-text">> -> {ok, #{subtype => <<"proto">>, mode => text}};
        <<"application/grpc-web-text+proto">> -> {ok, #{subtype => <<"proto">>, mode => text}};
        <<"application/grpc-web-text+json">> -> {ok, #{subtype => <<"json">>, mode => text}};
        _ -> error
    end.

-doc "响应头：content-type 按 grpc-web 的写法，其余与 gRPC 相同.".
-spec response_headers(info(), binary()) -> [{binary(), binary()}].
response_headers(#{subtype := Sub, mode := Mode}, Enc) ->
    CT = case Mode of
             binary -> <<"application/grpc-web+", Sub/binary>>;
             text -> <<"application/grpc-web-text+", Sub/binary>>
         end,
    [{<<"content-type">>, CT}]
        ++ case Enc of
               <<"identity">> -> [];
               _ -> [{<<"grpc-encoding">>, Enc}]
           end
        ++ [{<<"grpc-accept-encoding">>, bg_compress:accept_header()}].

-doc """
把请求头里的 content-type 换成原生 gRPC 的写法，好让 `bg_headers:parse_request/2` 照常解析
（metadata 里不会出现 content-type）；去掉浏览器 / HTTP/1.1 传输层的头。
""".
-spec request_headers([{binary(), binary()}], binary()) -> [{binary(), binary()}].
request_headers(Hs, Sub) ->
    Kept = [H || {K, _} = H <- Hs, not transport_header(K)],
    lists:keyreplace(<<"content-type">>, 1, Kept,
                     {<<"content-type">>, bg_headers:content_type(Sub)}).

transport_header(<<"sec-", _/binary>>) -> true;
transport_header(K) ->
    lists:member(K, [<<"host">>, <<"connection">>, <<"keep-alive">>, <<"content-length">>,
                     <<"transfer-encoding">>, <<"upgrade">>, <<"accept">>, <<"accept-encoding">>,
                     <<"accept-language">>, <<"origin">>, <<"referer">>, <<"pragma">>,
                     <<"cache-control">>, <<"x-grpc-web">>, <<"dnt">>]).


-doc """
trailers 帧：首字节 `0x80`（未压缩的 trailers），后面是长度与 HTTP/1 头块
（`key: value\r\n`，名字小写）。
""".
-spec trailer_frame([{binary(), binary()}]) -> binary().
trailer_frame(Trailers) ->
    Payload = iolist_to_binary(
                [[string:lowercase(K), <<": ">>, V, <<"\r\n">>] || {K, V} <- Trailers]),
    <<16#80, (byte_size(Payload)):32/big, Payload/binary>>.

%%--------------------------------------------------------------------
%% text 模式：base64

-doc "一个帧编成 base64（自带 padding，可以单独解开）。".
-spec encode_text(iodata()) -> binary().
encode_text(Frame) -> base64:encode(iolist_to_binary(Frame)).

-doc "解码一段 base64 文本（增量；不满 4 个字符的零头留在状态里等下一段）。".
-spec decode(binary(), map()) -> {ok, binary(), map()} | {error, bad_base64}.
decode(Text, #{buf := Buf} = St) ->
    Bin = <<Buf/binary, (strip_ws(Text))/binary>>,
    try take_groups(Bin, <<>>) of
        {Out, Rest} -> {ok, Out, St#{buf => Rest}}
    catch
        error:_ -> {error, bad_base64}
    end.

-doc "请求体收完时把剩下的零头解出来（正常情况下为空）。".
-spec decode_finish(map()) -> {ok, binary()} | {error, bad_base64}.
decode_finish(#{buf := <<>>}) -> {ok, <<>>};
decode_finish(#{buf := Buf}) when byte_size(Buf) rem 4 =:= 1 -> {error, bad_base64};
decode_finish(#{buf := Buf}) ->
    try {ok, base64:decode(pad(Buf))}
    catch error:_ -> {error, bad_base64}
    end.

%% 4 个字符一组；剩下的留在状态里
take_groups(<<G:4/binary, Rest/binary>>, Acc) ->
    D = base64:decode(G, #{padding => false}),
    take_groups(Rest, <<Acc/binary, D/binary>>);
take_groups(Bin, Acc) -> {Acc, Bin}.

strip_ws(Bin) ->
    binary:replace(binary:replace(binary:replace(Bin, <<"\r">>, <<>>), <<"\n">>, <<>>), <<" ">>, <<>>).

%% 补齐到 4 的倍数再解
pad(Bin) ->
    case byte_size(Bin) rem 4 of
        0 -> Bin;
        N -> <<Bin/binary, (binary:copy(<<"=">>, 4 - N))/binary>>
    end.

%%--------------------------------------------------------------------
%% CORS（浏览器用，见 grpc-web 的 browser-features.md）

-doc "CORS 响应头（普通响应用）；`Origin` 是 `access-control-allow-origin` 的取值。".
-spec cors_headers(binary()) -> [{binary(), binary()}].
cors_headers(Origin) ->
    [{<<"access-control-allow-origin">>, Origin},
     {<<"access-control-expose-headers">>,
      <<"grpc-status,grpc-message,grpc-status-details-bin,grpc-encoding,grpc-accept-encoding">>}].

-doc """
预检（OPTIONS）的 CORS 响应头。`RequestHeaders` 是请求的 `access-control-request-headers`：给了就原样
允许（自定义 metadata 也能过预检），没给用缺省列表。
""".
-spec cors_headers(binary(), binary() | undefined) -> [{binary(), binary()}].
cors_headers(Origin, RequestHeaders) ->
    Allow = case RequestHeaders of
                undefined -> <<"content-type,x-grpc-web,x-user-agent,grpc-timeout,authorization">>;
                _ -> RequestHeaders
            end,
    cors_headers(Origin)
        ++ [{<<"access-control-allow-headers">>, Allow},
            {<<"access-control-allow-methods">>, <<"POST,OPTIONS">>},
            {<<"access-control-max-age">>, <<"86400">>}].
