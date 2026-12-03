-module(bg_headers).
-moduledoc """
请求头、响应头、trailers 的公共部分（PROTOCOL-HTTP2.md，grpc-common.md §1、§9）。
伪头（`:method`、`:path`、`:status` 等）由 cowboy / gun 处理，这里只管普通头。

- content-type：接受 `application/grpc` 与任意 `application/grpc+<subtype>`（不分大小写，
  忽略 `;` 之后的参数）；`application/grpc-web*` 不算；非 gRPC 的 content-type 服务端回 415；
- 请求头顺序：`grpc-timeout` 紧跟伪头，然后 Call-Definition，最后自定义 metadata；没有
  deadline 就不发 `grpc-timeout`；
- 服务端响应不带 `user-agent`；Trailers-Only 只有 content-type + trailers；
- 请求头大小：缺省上限 8 KiB（规范建议值），按 name + value + 32 计算。
""".

-export([content_type/1, parse_content_type/1,
         request_headers/1, parse_request/1, parse_request/2,
         response_headers/1, parse_response/2,
         trailers/1, trailers_only/2, trailers_only/3, parse_trailers/2,
         default_max_header_size/0]).

-define(MAX_HEADER_SIZE, 8192).

-type headers() :: [{binary(), binary()}].

-spec default_max_header_size() -> pos_integer().
default_max_header_size() -> ?MAX_HEADER_SIZE.

%%--------------------------------------------------------------------
%% content-type

-doc "subtype → content-type。`proto` 发不带后缀的 `application/grpc`（各实现都认）。".
-spec content_type(binary()) -> binary().
content_type(<<"proto">>) -> <<"application/grpc">>;
content_type(Sub) -> <<"application/grpc+", Sub/binary>>.

-doc "content-type → subtype（小写）；不是 gRPC 时 `error`。".
-spec parse_content_type(binary() | undefined) -> {ok, binary()} | error.
parse_content_type(undefined) -> error;
parse_content_type(<<"application/grpc">>) -> {ok, <<"proto">>};
parse_content_type(<<"application/grpc+proto">>) -> {ok, <<"proto">>};
parse_content_type(<<"application/grpc+json">>) -> {ok, <<"json">>};
parse_content_type(CT) ->
    [Main | _] = binary:split(CT, <<";">>),
    case string:lowercase(bg_metadata:trim(Main)) of
        <<"application/grpc">> -> {ok, <<"proto">>};
        <<"application/grpc+", Sub/binary>> when Sub =/= <<>> -> {ok, Sub};
        _ -> error
    end.

%%--------------------------------------------------------------------
%% 请求

-doc """
客户端请求的普通头。选项：`deadline`、`subtype`（缺省 proto）、`encoding`（`grpc-encoding`，
identity 不发）、`accept_encoding`（缺省全部已支持的算法）、`user_agent`（缺省
`beamai_grpc:user_agent/0`）、`message_type`、`metadata`。
""".
-spec request_headers(map()) -> headers().
request_headers(Opts) ->
    Timeout = case bg_timeout:to_header(maps:get(deadline, Opts, infinity)) of
                  undefined -> [];
                  T -> [{<<"grpc-timeout">>, T}]
              end,
    Timeout
        ++ [{<<"te">>, <<"trailers">>},
            {<<"content-type">>, content_type(maps:get(subtype, Opts, <<"proto">>))}]
        ++ encoding(maps:get(encoding, Opts, <<"identity">>))
        ++ [{<<"grpc-accept-encoding">>, maps:get(accept_encoding, Opts, bg_compress:accept_header())}]
        ++ [{<<"user-agent">>, maps:get(user_agent, Opts, beamai_grpc:user_agent())}]
        ++ case maps:get(message_type, Opts, undefined) of
               undefined -> [];
               MT -> [{<<"grpc-message-type">>, MT}]
           end
        ++ bg_metadata:to_headers(maps:get(metadata, Opts, [])).

encoding(<<"identity">>) -> [];
encoding(identity) -> [];
encoding(E) -> [{<<"grpc-encoding">>, E}].

-spec parse_request(headers()) -> {ok, map()} | {error, {http, 415}} | {error, beamai_grpc:grpc_error(), headers()}.
parse_request(Hs) -> parse_request(Hs, #{}).

-doc """
服务端解析请求头。返回：

- `{ok, #{subtype, encoding, accept_encoding, deadline, metadata, user_agent, message_type}}`；
- `{error, {http, 415}}`：content-type 不是 gRPC；
- `{error, grpc_error(), ExtraTrailers}`：头太大（`resource_exhausted`）、`grpc-timeout` 非法
  （`internal`）、`grpc-encoding` 不支持（`unimplemented`，ExtraTrailers 带 `grpc-accept-encoding`）。

选项 `max_header_size`（缺省 8 KiB，`infinity` 不限）。
""".
-spec parse_request(headers(), #{max_header_size => non_neg_integer() | infinity}) ->
    {ok, map()} | {error, {http, 415}} | {error, beamai_grpc:grpc_error(), headers()}.
parse_request(Hs, Opts) ->
    Max = maps:get(max_header_size, Opts, ?MAX_HEADER_SIZE),
    Size = bg_metadata:wire_size(Hs),
    case parse_content_type(get(<<"content-type">>, Hs)) of
        error -> {error, {http, 415}};
        _ when Size > Max ->
            {error, #{status => resource_exhausted,
                      message => iolist_to_binary(io_lib:format("request headers too large (~b > ~b)", [Size, Max]))}, []};
        {ok, Sub} ->
            Enc = get(<<"grpc-encoding">>, Hs, <<"identity">>),
            case {bg_timeout:from_header(get(<<"grpc-timeout">>, Hs)), bg_compress:is_supported(Enc)} of
                {error, _} ->
                    {error, #{status => internal, message => <<"malformed grpc-timeout">>}, []};
                {{ok, _}, false} ->
                    {error, #{status => unimplemented, message => <<"grpc-encoding ", Enc/binary, " is not supported">>},
                     [{<<"grpc-accept-encoding">>, bg_compress:accept_header()}]};
                {{ok, Deadline}, true} ->
                    {ok, #{subtype => Sub, encoding => Enc, deadline => Deadline,
                           accept_encoding => bg_compress:parse_accept(get(<<"grpc-accept-encoding">>, Hs)),
                           metadata => bg_metadata:from_headers(Hs),
                           user_agent => get(<<"user-agent">>, Hs),
                           message_type => get(<<"grpc-message-type">>, Hs)}}
            end
    end.

%%--------------------------------------------------------------------
%% 响应

-doc "服务端响应头。选项：`subtype`、`encoding`、`accept_encoding`、`metadata`。不带 `user-agent`。".
-spec response_headers(map()) -> headers().
response_headers(Opts) ->
    [{<<"content-type">>, content_type(maps:get(subtype, Opts, <<"proto">>))}]
        ++ encoding(maps:get(encoding, Opts, <<"identity">>))
        ++ [{<<"grpc-accept-encoding">>, maps:get(accept_encoding, Opts, bg_compress:accept_header())}]
        ++ bg_metadata:to_headers(maps:get(metadata, Opts, [])).

-doc """
客户端解析响应头（不是 Trailers-Only 时）。返回 `{ok, #{subtype, encoding, accept_encoding,
metadata}}`，或 `{error, grpc_error()}`：HTTP 状态不是 200（按映射合成）、content-type 不是
gRPC（`unknown`）、`grpc-encoding` 不支持（`internal`，compression.md）。
""".
-spec parse_response(100..599, headers()) -> {ok, map()} | {error, beamai_grpc:grpc_error()}.
parse_response(200, Hs) ->
    Enc = get(<<"grpc-encoding">>, Hs, <<"identity">>),
    case {parse_content_type(get(<<"content-type">>, Hs)), bg_compress:is_supported(Enc)} of
        {error, _} ->
            {error, #{status => unknown,
                      message => <<"unexpected content-type: ", (get(<<"content-type">>, Hs, <<>>))/binary>>}};
        {{ok, _}, false} ->
            {error, #{status => internal, message => <<"server used unsupported grpc-encoding ", Enc/binary>>}};
        {{ok, Sub}, true} ->
            {ok, #{subtype => Sub, encoding => Enc,
                   accept_encoding => bg_compress:parse_accept(get(<<"grpc-accept-encoding">>, Hs)),
                   metadata => bg_metadata:from_headers(Hs)}}
    end;
parse_response(Http, Hs) ->
    %% 非 200：有 grpc-status 就以它为准，否则按 HTTP 状态合成
    case bg_error:from_trailers(Hs, Http) of
        {ok, _} -> {error, #{status => unknown, message => <<"grpc-status 0 with non-200 HTTP status">>}};
        {error, _} = E -> E
    end.

-doc """
trailers：`grpc-status`、`grpc-message`（百分号编码）、`grpc-status-details-bin`（非 ok 时），
再加上 `trailers` 里的自定义 metadata。参数是 `grpc_error()` 形状的 map（`ok` 也一样）。
""".
-spec trailers(#{status := beamai_grpc:status(), atom() => term()}) -> headers().
trailers(#{status := S} = E) ->
    [{<<"grpc-status">>, bg_status:to_header(S)}]
        ++ case maps:get(message, E, <<>>) of
               <<>> -> [];
               M -> [{<<"grpc-message">>, bg_message:encode(M)}]
           end
        ++ case bg_error:status_details(E) of
               undefined -> [];
               Bin -> [{<<"grpc-status-details-bin">>, base64:encode(Bin, #{padding => false})}]
           end
        ++ bg_metadata:to_headers(maps:get(trailers, E, [])).

-spec trailers_only(binary(), map()) -> headers().
trailers_only(Sub, E) -> trailers_only(Sub, E, []).

-doc "Trailers-Only（立即失败）：content-type + trailers；Extra 是额外的头（如 `grpc-accept-encoding`）。".
-spec trailers_only(binary(), map(), headers()) -> headers().
trailers_only(Sub, E, Extra) ->
    [{<<"content-type">>, content_type(Sub)} | Extra] ++ trailers(E).

-doc "客户端解析 trailers，见 `bg_error:from_trailers/2`。".
-spec parse_trailers(headers(), 100..599 | undefined) ->
    {ok, beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error()}.
parse_trailers(Hs, Http) -> bg_error:from_trailers(Hs, Http).

%%--------------------------------------------------------------------

get(K, Hs) -> get(K, Hs, undefined).

get(K, Hs, Default) ->
    case lists:keyfind(K, 1, Hs) of
        {K, V} -> bg_metadata:trim(V);
        false -> Default
    end.
