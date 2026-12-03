-module(bgs_web).
-moduledoc """
grpc-web 服务端支持（PROTOCOL-WEB.md）。

与原生 gRPC 的差别只有三处：

- content-type：`application/grpc-web[+proto|+json]`（二进制）或
  `application/grpc-web-text[+proto|+json]`（base64）；
- 不需要 `te: trailers` 头；
- trailers 不走 HTTP/2 trailers，而是作为响应体的最后一个帧（首字节最高位为 1），
  帧内容是 HTTP/1 头块（`key: value\r\n`，小写名）。

请求体的帧格式与 gRPC 一样（1 字节标志 + 4 字节长度 + 消息）。text 模式下整个 body 做
base64：服务端按 3 字节一组增量编码，最后一段用 `encode_finish/1` 补 padding；
请求方向按 4 个字符一组增量解码，容忍分组落在两个 TCP 段之间。
""".

-export([content_type/1, response_headers/2, request_headers/2, trailer_frame/1,
         encode/2, encode_finish/1, decode/2, decode_finish/1, cors_headers/1]).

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
（其余头不变，metadata 里不会出现 content-type）。
""".
-spec request_headers([{binary(), binary()}], binary()) -> [{binary(), binary()}].
request_headers(Hs, Sub) ->
    lists:keyreplace(<<"content-type">>, 1, Hs,
                     {<<"content-type">>, bg_headers:content_type(Sub)}).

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

-doc "把一段字节编成 base64（增量；不足 3 字节的尾巴留在状态里）.".
-spec encode(binary(), map()) -> {binary(), map()}.
encode(Data, #{buf := Buf} = St) ->
    All = <<Buf/binary, Data/binary>>,
    N = byte_size(All) - byte_size(All) rem 3,
    <<Out:N/binary, Rest/binary>> = All,
    {base64:encode(Out), St#{buf => Rest}}.

-doc "text 模式的 body 结束时把不足 3 字节的尾巴用 `=` 补齐并输出。".
-spec encode_finish(map()) -> binary().
encode_finish(#{buf := <<>>}) -> <<>>;
encode_finish(#{buf := Buf}) -> base64:encode(Buf).

-doc "解码一段 base64 文本（增量；解不出来的整组丢掉前面的，留在状态里等下一段）.".
-spec decode(binary(), map()) -> {binary(), map()}.
decode(Text, #{buf := Buf} = St) ->
    Bin = <<Buf/binary, (strip_ws(Text))/binary>>,
    {Out, Rest} = take_groups(Bin, <<>>),
    {Out, St#{buf => Rest}}.

-doc "请求体收完时把剩下的零头解出来（正常情况下为空）.".
-spec decode_finish(map()) -> binary().
decode_finish(#{buf := Buf}) ->
    case Buf of
        <<>> -> <<>>;
        _ -> base64:decode(pad(Buf))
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

-doc "CORS 响应头；`Origin` 是 `access-control-allow-origin` 的取值.".
-spec cors_headers(binary()) -> [{binary(), binary()}].
cors_headers(Origin) ->
    [{<<"access-control-allow-origin">>, Origin},
     {<<"access-control-expose-headers">>,
      <<"grpc-status,grpc-message,grpc-status-details-bin">>},
     {<<"access-control-allow-headers">>,
      <<"content-type,x-grpc-web,x-user-agent,grpc-timeout,authorization">>},
     {<<"access-control-allow-methods">>, <<"POST,OPTIONS">>},
     {<<"access-control-max-age">>, <<"86400">>}].
