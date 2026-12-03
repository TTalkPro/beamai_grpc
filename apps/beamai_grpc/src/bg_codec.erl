-module(bg_codec).
-moduledoc """
消息编解码器（grpc-common.md §1）。content-type `application/grpc+<subtype>` 的 subtype
决定用哪个编解码器；`application/grpc`（无 subtype）等于 `proto`。

内置 `bg_codec_proto`（`proto`，缺省）与 `bg_codec_json`（`json`）；自定义编解码器实现本
behaviour，在 server / channel 的配置里列出即可（`lookup/2` 的第二个参数）。

上下文 `ctx()`：`type` 是消息全名；`pb_module` 是生成模块（桩里的方法元数据带着），
没有时经 `beamai_protobuf` 的注册表查找。
""".

-export([lookup/1, lookup/2, builtin/0, encode/3, decode/3, pb_for/2]).

-export_type([ctx/0]).

-type ctx() :: #{type := atom(), pb_module => module(), atom() => term()}.

-callback content_subtype() -> binary().
-callback encode(Msg :: term(), ctx()) -> {ok, iodata()} | {error, term()}.
-callback decode(binary(), ctx()) -> {ok, term()} | {error, term()}.

-spec builtin() -> [module()].
builtin() -> [bg_codec_proto, bg_codec_json].

-spec lookup(binary()) -> {ok, module()} | error.
lookup(Subtype) -> lookup(Subtype, []).

-doc "按 subtype（不分大小写）找编解码器：先自定义，再内置。".
-spec lookup(binary(), [module()]) -> {ok, module()} | error.
lookup(<<"proto">>, []) -> {ok, bg_codec_proto};
lookup(<<"json">>, []) -> {ok, bg_codec_json};
lookup(Subtype, Custom) ->
    S = string:lowercase(Subtype),
    case [M || M <- Custom ++ builtin(), subtype(M) =:= S] of
        [M | _] -> {ok, M};
        [] -> error
    end.

%% 编解码器的 subtype（小写）；每个模块只算一次，缓存在 persistent_term
subtype(M) ->
    case persistent_term:get({?MODULE, subtype, M}, undefined) of
        undefined ->
            S = string:lowercase(M:content_subtype()),
            persistent_term:put({?MODULE, subtype, M}, S),
            S;
        S ->
            S
    end.

-doc "编码；失败（含异常）时 `internal`。".
-spec encode(module(), term(), ctx()) -> {ok, iodata()} | {error, beamai_grpc:grpc_error()}.
encode(Mod, Msg, Ctx) ->
    wrap(fun() -> Mod:encode(Msg, Ctx) end, "failed to encode message").

-doc "解码；失败（含异常）时 `internal`（与 grpc-go 一致）。".
-spec decode(module(), binary(), ctx()) -> {ok, term()} | {error, beamai_grpc:grpc_error()}.
decode(Mod, Bin, Ctx) ->
    wrap(fun() -> Mod:decode(Bin, Ctx) end, "failed to decode message").

wrap(F, What) ->
    try F() of
        {ok, _} = Ok -> Ok;
        {error, Why} -> {error, internal(What, Why)}
    catch
        Class:Why -> {error, internal(What, {Class, Why})}
    end.

internal(What, Why) ->
    #{status => internal, message => iolist_to_binary(io_lib:format("~ts: ~0tp", [What, Why]))}.

-doc """
方法元数据里的 `pb_module` 是定义服务的那个文件的模块；请求 / 响应类型可能定义在它 import 的
文件里（例如 grpc.testing.TestService 的消息在 messages.proto）。给出真正定义 Type 的模块：
PbModule 自己有就用它，否则按 `bpb_registry` 找；结果缓存在 persistent_term（每个组合只算一次）。
""".
-spec pb_for(module(), atom()) -> module().
pb_for(Pb, Type) ->
    Key = {?MODULE, Pb, Type},
    case persistent_term:get(Key, undefined) of
        undefined ->
            M = case lists:member(Type, Pb:message_names()) of
                    true -> Pb;
                    false ->
                        case bpb_registry:lookup(Type) of
                            {ok, Def} -> Def;
                            error -> Pb
                        end
                end,
            persistent_term:put(Key, M),
            M;
        M -> M
    end.
