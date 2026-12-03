-module(bpb_ext).
-moduledoc """
扩展字段（designs/protobuf-runtime.md §4）。

解码时扩展范围内的字段先以原始字节收进 `'$extensions'`（`#{Number => {raw, Bytes}}`），
`get/2` 时再按注册表里的定义惰性解码；`set/3` 写入已解码的值。编码时两种形式都接受。
""".

-export([get/2, get/3, set/3, clear/2, has/2, encode/4]).

-doc "取扩展值；没有设置时返回 `undefined`。".
-spec get(map(), atom()) -> term().
get(Msg, ExtName) -> get(Msg, ExtName, undefined).

-doc "取扩展值；没有设置时返回 Default。".
-spec get(map(), atom(), term()) -> term().
get(Msg, ExtName, Default) ->
    #{number := N, module := Mod} = def(ExtName),
    case maps:get('$extensions', Msg, #{}) of
        #{N := {raw, Bin}} ->
            case Mod:'$decode_ext'(ExtName, Bin, 100, #{max_depth => 100, discard_unknown => false,
                                                       check_required => true}) of
                undefined -> Default;
                V -> V
            end;
        #{N := V} -> V;
        #{} -> Default
    end.

-doc "设置扩展值（已解码的形式）。".
-spec set(map(), atom(), term()) -> map().
set(Msg, ExtName, Value) ->
    #{number := N} = def(ExtName),
    X = maps:get('$extensions', Msg, #{}),
    Msg#{'$extensions' => X#{N => Value}}.

-doc "清除扩展。".
-spec clear(map(), atom()) -> map().
clear(Msg, ExtName) ->
    #{number := N} = def(ExtName),
    case Msg of
        #{'$extensions' := X} -> Msg#{'$extensions' := maps:remove(N, X)};
        #{} -> Msg
    end.

-doc "是否设置了扩展。".
-spec has(map(), atom()) -> boolean().
has(Msg, ExtName) ->
    #{number := N} = def(ExtName),
    is_map_key(N, maps:get('$extensions', Msg, #{})).

-doc false.
-spec encode(atom(), pos_integer(), term(), map()) -> iodata().
encode(_Extendee, _N, {raw, Bin}, _O) ->
    Bin;
encode(Extendee, N, Value, O) ->
    case bpb_registry:lookup_ext(Extendee, N) of
        {ok, #{name := Name, module := Mod}} -> Mod:'$encode_ext'(Name, Value, O);
        error -> erlang:error({protobuf_encode, unknown_extension, #{extendee => Extendee, number => N}})
    end.

def(ExtName) ->
    case bpb_registry:lookup_ext_name(ExtName) of
        {ok, D} -> D;
        error -> erlang:error({unknown_extension, ExtName})
    end.
