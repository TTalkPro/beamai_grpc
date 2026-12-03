-module(bg_error).
-moduledoc """
`beamai_grpc:grpc_error()` 的构造、`google.rpc.Status` 详情（`grpc-status-details-bin`），
以及从 trailers 还原调用结果（grpc-common.md §1、§9.3）。

- `details` 是 `google.protobuf.Any` 列表（`#{type_url, value}`）；`detail/2` 打包、`unpack/1`
  拆包，另有 error_details.proto 各类型的快捷构造（`error_info/3`、`retry_info/1` 等）；
- 收到的原始 `grpc-status-details-bin` 留在 `status_details` 里，代理场景原样转发；
- 解析 trailers 时校验详情里的 code 与 `grpc-status` 一致（规范要求消费方 MUST 校验），
  不一致或解不开都判 `internal`。
""".

-export([new/1, new/2, new/3, raise/1, raise/2, raise/3, from_exception/3,
         status_details/1, decode_status_details/2, from_trailers/2,
         detail/2, unpack/1,
         error_info/3, retry_info/1, debug_info/2, quota_failure/1, precondition_failure/1,
         bad_request/1, request_info/2, resource_info/4, help/1, localized_message/2]).

-define(TYPE_PREFIX, "type.googleapis.com/").

-type grpc_error() :: beamai_grpc:grpc_error().

%%--------------------------------------------------------------------
%% 构造

-spec new(beamai_grpc:status()) -> grpc_error().
new(Status) -> #{status => Status}.

-spec new(beamai_grpc:status(), unicode:chardata()) -> grpc_error().
new(Status, Msg) -> #{status => Status, message => unicode:characters_to_binary(Msg)}.

-spec new(beamai_grpc:status(), unicode:chardata(), [map()]) -> grpc_error().
new(Status, Msg, Details) -> (new(Status, Msg))#{details => Details}.

-doc "handler 里直接抛出：server 捕获 `throw({grpc_error, E})` 后按 E 结束调用。".
-spec raise(grpc_error()) -> no_return().
raise(#{status := _} = E) -> throw({grpc_error, E}).

-spec raise(beamai_grpc:status(), unicode:chardata()) -> no_return().
raise(Status, Msg) -> raise(new(Status, Msg)).

-spec raise(beamai_grpc:status(), unicode:chardata(), [map()]) -> no_return().
raise(Status, Msg, Details) -> raise(new(Status, Msg, Details)).

-doc """
把 handler 里的异常换成 grpc_error：`throw({grpc_error, E})` 原样；其余一律 `unknown`
（消息里不带异常细节，避免把内部信息泄露给客户端）。
""".
-spec from_exception(error | exit | throw, term(), list()) -> grpc_error().
from_exception(throw, {grpc_error, #{status := _} = E}, _Stack) -> E;
from_exception(_Class, _Reason, _Stack) -> #{status => unknown, message => <<"unexpected error in handler">>}.

%%--------------------------------------------------------------------
%% grpc-status-details-bin

-doc """
要发的 `grpc-status-details-bin`（原始字节，base64 由 `bg_headers` 做）：有 `status_details`
（透传）就用它；否则有 `details` 时编码 `google.rpc.Status`；`ok` 不带详情。
""".
-spec status_details(grpc_error()) -> binary() | undefined.
status_details(#{status := ok}) -> undefined;
status_details(#{status_details := Bin}) when is_binary(Bin) -> Bin;
status_details(#{status := S, details := [_ | _] = Ds} = E) ->
    iolist_to_binary(google_rpc_status_pb:encode_msg(
                       #{code => bg_status:to_int(S), message => maps:get(message, E, <<>>), details => Ds},
                       'google.rpc.Status'));
status_details(_) -> undefined.

-doc "解码详情并校验 code 与 `grpc-status` 一致。".
-spec decode_status_details(binary(), beamai_grpc:status()) ->
    {ok, [map()]} | {error, malformed | {code_mismatch, integer()}}.
decode_status_details(Bin, Status) ->
    try google_rpc_status_pb:decode_msg(Bin, 'google.rpc.Status') of
        M ->
            Code = maps:get(code, M, 0),
            case bg_status:to_int(Status) of
                Code -> {ok, maps:get(details, M, [])};
                _ -> {error, {code_mismatch, Code}}
            end
    catch
        error:_ -> {error, malformed}
    end.

-doc """
从 trailers（或 Trailers-Only 的头）还原调用结果。HttpStatus 是 `:status`（没有时 `undefined`）。

- 有 `grpc-status`：以它为准（即使 HTTP 状态不是 200）；不是数字判 `internal`；
- 没有：按 HTTP 状态合成（`bg_status:from_http/1`），200 / 未知判 `unknown`；
- `ok` 返回 `{ok, Metadata}`，其余 `{error, grpc_error()}`（`trailers` 带上自定义 metadata）。
""".
-spec from_trailers([{binary(), binary()}], 100..599 | undefined) ->
    {ok, beamai_grpc:metadata()} | {error, grpc_error()}.
from_trailers(Headers, HttpStatus) ->
    Md = bg_metadata:from_headers(Headers),
    case lists:keyfind(<<"grpc-status">>, 1, Headers) of
        {_, Raw} ->
            case bg_status:from_header(bg_metadata:trim(Raw)) of
                {ok, ok} -> {ok, Md};
                {ok, S} -> {error, with_details(S, Headers, Md)};
                error -> {error, #{status => internal, message => <<"malformed grpc-status: ", Raw/binary>>,
                                   trailers => Md}}
            end;
        false ->
            {error, (synthesize(HttpStatus))#{trailers => Md}}
    end.

with_details(S, Headers, Md) ->
    Base = case lists:keyfind(<<"grpc-message">>, 1, Headers) of
               {_, M} -> #{status => S, message => bg_message:decode(M), trailers => Md};
               false -> #{status => S, trailers => Md}
           end,
    case lists:keyfind(<<"grpc-status-details-bin">>, 1, Headers) of
        false -> Base;
        {_, B64} ->
            case b64(B64) of
                {ok, Bin} ->
                    case decode_status_details(Bin, S) of
                        {ok, Ds} -> Base#{details => Ds, status_details => Bin};
                        {error, malformed} ->
                            #{status => internal, message => <<"malformed grpc-status-details-bin">>, trailers => Md};
                        {error, {code_mismatch, C}} ->
                            #{status => internal, trailers => Md,
                              message => iolist_to_binary(io_lib:format(
                                           "grpc-status-details-bin code ~b contradicts grpc-status ~b",
                                           [C, bg_status:to_int(S)]))}
                    end;
                error ->
                    #{status => internal, message => <<"malformed grpc-status-details-bin">>, trailers => Md}
            end
    end.

b64(V) ->
    try {ok, base64:decode(bg_metadata:trim(V), #{padding => false})}
    catch error:_ -> error
    end.

synthesize(undefined) -> #{status => unknown, message => <<"missing grpc-status">>};
synthesize(200) -> #{status => unknown, message => <<"missing grpc-status">>};
synthesize(Http) ->
    S = case bg_status:from_http(Http) of
            skip -> unknown;
            X -> X
        end,
    #{status => S, message => iolist_to_binary(io_lib:format("unexpected HTTP status code ~b", [Http]))}.

%%--------------------------------------------------------------------
%% google.protobuf.Any 与 error_details

-doc "打包成 Any：Type 是消息全名，Msg 按它的生成模块编码。".
-spec detail(atom(), map()) -> map().
detail(Type, Msg) ->
    {ok, Bin} = beamai_protobuf:encode(Msg, Type),
    #{type_url => <<?TYPE_PREFIX, (atom_to_binary(Type))/binary>>, value => iolist_to_binary(Bin)}.

-doc "拆 Any：找不到类型或解不开时 `error`。".
-spec unpack(map()) -> {ok, atom(), map()} | error.
unpack(#{type_url := Url, value := Bin}) ->
    Name = lists:last(binary:split(Url, <<"/">>, [global])),
    try binary_to_existing_atom(Name) of
        Type ->
            case beamai_protobuf:decode(Bin, Type) of
                {ok, Msg} -> {ok, Type, Msg};
                {error, _} -> error
            end
    catch
        error:badarg -> error
    end;
unpack(_) -> error.

-spec error_info(unicode:chardata(), unicode:chardata(), #{binary() => binary()}) -> map().
error_info(Reason, Domain, Meta) ->
    rpc('google.rpc.ErrorInfo', #{reason => b(Reason), domain => b(Domain), metadata => Meta}).

-doc "建议的重试间隔（毫秒）。".
-spec retry_info(non_neg_integer()) -> map().
retry_info(Ms) ->
    rpc('google.rpc.RetryInfo', #{retry_delay => #{seconds => Ms div 1000, nanos => (Ms rem 1000) * 1000000}}).

-spec debug_info([unicode:chardata()], unicode:chardata()) -> map().
debug_info(Stack, Detail) ->
    rpc('google.rpc.DebugInfo', #{stack_entries => [b(S) || S <- Stack], detail => b(Detail)}).

-doc "`[{Subject, Description}]`。".
-spec quota_failure([{unicode:chardata(), unicode:chardata()}]) -> map().
quota_failure(Vs) ->
    rpc('google.rpc.QuotaFailure', #{violations => [#{subject => b(S), description => b(D)} || {S, D} <- Vs]}).

-doc "`[{Type, Subject, Description}]`。".
-spec precondition_failure([{unicode:chardata(), unicode:chardata(), unicode:chardata()}]) -> map().
precondition_failure(Vs) ->
    rpc('google.rpc.PreconditionFailure',
        #{violations => [#{type => b(T), subject => b(S), description => b(D)} || {T, S, D} <- Vs]}).

-doc "`[{Field, Description}]`。".
-spec bad_request([{unicode:chardata(), unicode:chardata()}]) -> map().
bad_request(Vs) ->
    rpc('google.rpc.BadRequest', #{field_violations => [#{field => b(F), description => b(D)} || {F, D} <- Vs]}).

-spec request_info(unicode:chardata(), unicode:chardata()) -> map().
request_info(Id, Serving) ->
    rpc('google.rpc.RequestInfo', #{request_id => b(Id), serving_data => b(Serving)}).

-spec resource_info(unicode:chardata(), unicode:chardata(), unicode:chardata(), unicode:chardata()) -> map().
resource_info(Type, Name, Owner, Desc) ->
    rpc('google.rpc.ResourceInfo', #{resource_type => b(Type), resource_name => b(Name),
                                     owner => b(Owner), description => b(Desc)}).

-doc "`[{Description, Url}]`。".
-spec help([{unicode:chardata(), unicode:chardata()}]) -> map().
help(Links) ->
    rpc('google.rpc.Help', #{links => [#{description => b(D), url => b(U)} || {D, U} <- Links]}).

-spec localized_message(unicode:chardata(), unicode:chardata()) -> map().
localized_message(Locale, Msg) ->
    rpc('google.rpc.LocalizedMessage', #{locale => b(Locale), message => b(Msg)}).

rpc(Type, Msg) ->
    #{type_url => <<?TYPE_PREFIX, (atom_to_binary(Type))/binary>>,
      value => iolist_to_binary(google_rpc_error_details_pb:encode_msg(Msg, Type))}.

b(X) -> unicode:characters_to_binary(X).
