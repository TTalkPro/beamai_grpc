-module(bpb_json).
-moduledoc """
protobuf JSON 映射（designs/protobuf-runtime.md §5，规则按 programming-guides/json.md）。

生成模块的 `to_json/2,3`、`from_json/2,3` 转调这里，字段元数据来自生成模块的 `'$json'/1`。
JSON 项与 stdlib `json` 相同：对象是键为二进制的 map，`null` 是原子 `null`。

```erlang
Term = Mod:to_json(Msg, 'pkg.Msg'),
iolist_to_binary(bpb_json:encode(Term)),
Msg = Mod:from_json(bpb_json:decode(Bin), 'pkg.Msg').
```

选项：

- `emit_defaults`：隐式存在性字段的零值、空的 repeated / map 也输出；
- `use_proto_names`：输出用 .proto 原名（缺省 lowerCamelCase / `json_name`）；
- `enum_as_int`：枚举输出数字；
- `ignore_unknown`：解析时忽略未知字段和未知的枚举名。

错误抛 `error({protobuf_json, Reason, Context})`。
""".

-export([to_json/4, from_json/4, encode/1, decode/1]).

-define(WRAPPERS, #{'google.protobuf.DoubleValue' => double, 'google.protobuf.FloatValue' => float,
                    'google.protobuf.Int64Value' => int64, 'google.protobuf.UInt64Value' => uint64,
                    'google.protobuf.Int32Value' => int32, 'google.protobuf.UInt32Value' => uint32,
                    'google.protobuf.BoolValue' => bool, 'google.protobuf.StringValue' => string,
                    'google.protobuf.BytesValue' => bytes}).

%%====================================================================
%% 文本层
%%====================================================================

-doc "JSON 项编码成文本。".
-spec encode(json:encode_value()) -> iodata().
encode(Term) -> json:encode(Term).

-doc "解析 JSON 文本：`null` 为原子 `null`；对象里键重复、值后面还有别的内容都报错。".
-spec decode(iodata()) -> json:decode_value().
decode(Text) ->
    Bin = iolist_to_binary(Text),
    Decoders = #{null => null,
                 object_finish => fun(Pairs, Old) ->
                                          M = maps:from_list(Pairs),
                                          case map_size(M) =:= length(Pairs) of
                                              true -> {M, Old};
                                              false -> fail(duplicate_key, #{})
                                          end
                                  end},
    try json:decode(Bin, ok, Decoders) of
        {Term, ok, Rest} ->
            case string:trim(Rest) of
                <<>> -> Term;
                _ -> fail(trailing_data, #{})
            end
    catch
        error:{protobuf_json, _, _} = E -> erlang:error(E);
        error:Why -> fail(invalid_json, #{reason => Why})
    end.

%%====================================================================
%% 消息 → JSON
%%====================================================================

-doc "消息 → JSON 项。".
-spec to_json(module(), map(), atom(), list() | map()) -> json:encode_value().
to_json(Mod, Msg, Name, Opts) ->
    msg_to(Mod, Msg, Name, opts(Opts)).

msg_to(Mod, Msg, Name, O) when is_map(Msg) ->
    case wkt(Name) of
        true -> wkt_to(Name, Mod, Msg, O);
        false -> plain_to(Mod, Msg, Name, O)
    end;
msg_to(_Mod, Msg, Name, _O) ->
    fail(not_a_map, #{message => Name, value => Msg}).

plain_to(Mod, Msg, Name, O) ->
    #{fields := Fs, oneof := OM} = Mod:'$json'(Name),
    Init = exts_to(Msg, Name, O),
    lists:foldl(fun(F, Acc) ->
                        case field_value(F, Msg, OM) of
                            none -> Acc;
                            {ok, V} ->
                                case emit(F, V, O) of
                                    false -> Acc;
                                    true -> Acc#{key(F, O) => field_to(F, V, O)}
                                end
                        end
                end, Init, Fs).

%% 扩展输出成 "[pkg.ext]"；注册表里找不到定义的跳过
exts_to(#{'$extensions' := X} = Msg, Name, O) ->
    maps:fold(fun(N, _, Acc) ->
                      case bpb_registry:lookup_ext(Name, N) of
                          {ok, #{name := XN, module := XMod}} ->
                              #{fields := [F]} = XMod:'$json'(XN),
                              Acc#{maps:get(json, F) => field_to(F, bpb_ext:get(Msg, XN), O)};
                          error -> Acc
                      end
              end, #{}, X);
exts_to(_Msg, _Name, _O) ->
    #{}.

key(#{name := N}, #{use_proto_names := true}) -> atom_to_binary(N);
key(#{json := J}, _O) -> J.

field_value(#{oneof := OO, name := N}, Msg, tagged) when OO =/= none ->
    case Msg of
        #{OO := {N, V}} -> {ok, V};
        #{} -> none
    end;
field_value(#{name := N}, Msg, _OM) ->
    case Msg of
        #{N := V} -> {ok, V};
        #{} -> none
    end.

%% 是否输出：显式存在性有值就输出；隐式存在性 / repeated / map 非零值才输出
emit(_F, _V, #{emit_defaults := true}) -> true;
emit(#{type := {map, _, _}}, V, _O) -> V =/= #{};
emit(#{label := repeated}, V, _O) -> V =/= [];
emit(#{presence := explicit}, _V, _O) -> true;
emit(#{oneof := OO}, _V, _O) when OO =/= none -> true;
emit(#{type := T}, V, _O) -> not is_zero(T, V).

is_zero({enum, Mod, E, _}, V) -> V =:= 0 orelse (is_atom(V) andalso enum_int(Mod, E, V) =:= 0);
is_zero({message, _, _}, _V) -> false;
is_zero(T, V) when T =:= float; T =:= double -> V =:= +0.0 orelse V =:= 0;
is_zero(bool, V) -> V =:= false;
is_zero(T, V) when T =:= string; T =:= bytes -> V =:= <<>>;
is_zero(_T, V) -> V =:= 0.

field_to(#{type := {map, KT, VT}}, V, O) when is_map(V) ->
    maps:fold(fun(K, X, Acc) -> Acc#{map_key_to(KT, K) => value_to(VT, X, O)} end, #{}, V);
field_to(#{label := repeated, type := T}, V, O) when is_list(V) ->
    [value_to(T, X, O) || X <- V];
field_to(#{type := T}, V, O) ->
    value_to(T, V, O).

map_key_to(bool, true) -> <<"true">>;
map_key_to(bool, false) -> <<"false">>;
map_key_to(T, K) when T =:= string -> K;
map_key_to(_T, K) when is_integer(K) -> integer_to_binary(K).

value_to({message, Mod, N}, V, O) -> msg_to(Mod, V, N, O);
value_to({enum, _Mod, 'google.protobuf.NullValue', _}, _V, _O) -> null;
value_to({enum, Mod, E, _}, V, O) ->
    case maps:get(enum_as_int, O, false) of
        true -> enum_int(Mod, E, V);
        false ->
            case is_atom(V) of
                true -> atom_to_binary(V);
                false ->
                    case Mod:enum_symbol(E, V) of
                        A when is_atom(A) -> atom_to_binary(A);
                        I -> I
                    end
            end
    end;
value_to(T, V, _O) -> scalar_to(T, V).

scalar_to(T, V) when T =:= int64; T =:= uint64; T =:= sint64; T =:= fixed64; T =:= sfixed64 ->
    integer_to_binary(V);
scalar_to(T, V) when T =:= float; T =:= double ->
    case V of
        infinity -> <<"Infinity">>;
        '-infinity' -> <<"-Infinity">>;
        nan -> <<"NaN">>;
        _ when is_integer(V) -> float(V);
        _ -> V
    end;
scalar_to(bytes, V) -> base64:encode(V);
scalar_to(_T, V) -> V.

enum_int(_Mod, _E, V) when is_integer(V) -> V;
enum_int(Mod, E, V) -> Mod:enum_value(E, V).

%%====================================================================
%% JSON → 消息
%%====================================================================

-doc "JSON 项 → 消息（形状与 `decode_msg` 的结果相同：隐式存在性字段补零值等）。".
-spec from_json(module(), json:decode_value(), atom(), list() | map()) -> map().
from_json(Mod, Term, Name, Opts) ->
    Msg = msg_from(Mod, Term, Name, opts(Opts)),
    %% 经二进制往返一次，得到与 decode_msg 相同的规范形状
    try as_map(Mod, Mod:decode_msg(iolist_to_binary(Mod:encode_msg(Msg, Name)), Name), Name)
    catch
        error:{protobuf_encode, Why, Ctx} -> fail(Why, Ctx);
        error:{protobuf_decode, Why, Ctx} -> fail(Why, Ctx)
    end.

%% msg_format 为 records / native_records 的模块，decode_msg 返回 record；
%% 这里统一用 map（这些模块导出 '$to_map'/2，调用前模块已因 decode_msg 加载）
as_map(_Mod, Msg, _Name) when is_map(Msg) -> Msg;
as_map(Mod, Msg, Name) -> Mod:'$to_map'(Msg, Name).

msg_from(Mod, T, Name, O) ->
    case wkt(Name) of
        true -> wkt_from(Name, Mod, T, O);
        false -> plain_from(Mod, T, Name, O)
    end.

plain_from(Mod, T, Name, O) when is_map(T) ->
    #{fields := Fs, oneof := OM} = Mod:'$json'(Name),
    Index = maps:from_list(lists:append([[{J, F}, {atom_to_binary(N), F}] || #{json := J, name := N} = F <- Fs])),
    {Msg, _} = maps:fold(fun(K, V, {Acc, Seen}) ->
                                 case maps:find(K, Index) of
                                     error when binary_part(K, 0, min(1, byte_size(K))) =:= <<"[">> ->
                                         {ext_from(K, V, Acc, Name, O), Seen};
                                     error ->
                                         case maps:get(ignore_unknown, O, false) of
                                             true -> {Acc, Seen};
                                             false -> fail(unknown_field, #{message => Name, field => K})
                                         end;
                                     {ok, #{name := FN} = F} ->
                                         lists:member(FN, Seen) andalso
                                             fail(duplicate_field, #{message => Name, field => K}),
                                         {put_field(F, V, Acc, OM, Name, O), [FN | Seen]}
                                 end
                         end, {#{}, []}, T),
    OM =:= flat andalso
        [fail(oneof_conflict, #{message => Name, oneof => OO})
         || OO <- lists:usort([X || #{oneof := X} <- Fs, X =/= none]),
            length([1 || #{oneof := X, name := FN} <- Fs, X =:= OO, is_map_key(FN, Msg)]) > 1],
    Msg;
plain_from(_Mod, T, Name, _O) ->
    fail(expected_object, #{message => Name, value => T}).

put_field(#{type := Type} = F, null, Acc, OM, Name, O) ->
    %% null 等于没设置；例外：google.protobuf.Value 与 NullValue 的 null 是一个值
    case Type of
        {message, _, 'google.protobuf.Value'} when map_get(label, F) =:= single ->
            set(F, #{kind => {null_value, 'NULL_VALUE'}}, Acc, OM, Name);
        {enum, _, 'google.protobuf.NullValue', _} when map_get(label, F) =:= single ->
            set(F, 'NULL_VALUE', Acc, OM, Name);
        _ -> ok(Acc, O)
    end;
put_field(#{type := {map, KT, VT}, name := N} = F, V, Acc, OM, Name, O) when is_map(V) ->
    M = maps:fold(fun(K, X, MAcc) ->
                          X =:= null andalso not is_value(VT) andalso fail(null_in_map, #{field => N}),
                          case value_from(VT, X, O) of
                              skip -> MAcc;
                              {ok, Val} -> MAcc#{map_key_from(KT, K) => Val}
                          end
                  end, #{}, V),
    set(F, M, Acc, OM, Name);
put_field(#{type := {map, _, _}, name := N}, V, _Acc, _OM, _Name, _O) ->
    fail(expected_object, #{field => N, value => V});
put_field(#{label := repeated, type := T, name := N} = F, V, Acc, OM, Name, O) when is_list(V) ->
    L = [case X =:= null andalso not is_value(T) of
             true -> fail(null_in_list, #{field => N});
             false -> value_from(T, X, O)
         end || X <- V],
    set(F, [X || {ok, X} <- L], Acc, OM, Name);
put_field(#{label := repeated, name := N}, V, _Acc, _OM, _Name, _O) ->
    fail(expected_list, #{field => N, value => V});
put_field(#{type := T} = F, V, Acc, OM, Name, O) ->
    case value_from(T, V, O) of
        skip -> Acc;
        {ok, X} -> set(F, X, Acc, OM, Name)
    end.

ok(Acc, _O) -> Acc.

%% "[pkg.ext]"：按扩展定义解析，写进 '$extensions'
ext_from(K, V, Acc, Name, O) ->
    Inner = binary_part(K, 1, byte_size(K) - 2),
    Def = try binary_to_existing_atom(Inner) of
              XN -> case bpb_registry:lookup_ext_name(XN) of
                        {ok, #{extendee := Name} = D} -> {ok, D};
                        _ -> error
                    end
          catch error:badarg -> error
          end,
    case {Def, maps:get(ignore_unknown, O, false)} of
        {{ok, #{name := XN2, module := XMod}}, _} ->
            #{fields := [F]} = XMod:'$json'(XN2),
            case put_field(F, V, #{}, tagged, Name, O) of
                #{XN2 := Val} -> bpb_ext:set(Acc, XN2, Val);
                #{} -> Acc
            end;
        {error, true} -> Acc;
        {error, false} -> fail(unknown_field, #{message => Name, field => K})
    end.

is_value({message, _, 'google.protobuf.Value'}) -> true;
is_value(_) -> false.

%% 同一个 oneof 只能出现一个成员（flat 模式在 plain_from 末尾检查）
set(#{oneof := OO, name := N}, V, Acc, tagged, Name) when OO =/= none ->
    case is_map_key(OO, Acc) of
        true -> fail(oneof_conflict, #{message => Name, oneof => OO});
        false -> Acc#{OO => {N, V}}
    end;
set(#{name := N}, V, Acc, _OM, _Name) ->
    Acc#{N => V}.

map_key_from(string, K) -> K;
map_key_from(bool, <<"true">>) -> true;
map_key_from(bool, <<"false">>) -> false;
map_key_from(T, K) ->
    case catch binary_to_integer(K) of
        I when is_integer(I) -> check_int(T, I);
        _ -> fail(bad_map_key, #{key => K})
    end.

%% 返回 {ok, V} 或 skip（ignore_unknown 下的未知枚举名）
value_from({message, Mod, N}, V, O) -> {ok, msg_from(Mod, V, N, O)};
value_from({enum, Mod, E, Closed}, V, O) -> enum_from(Mod, E, Closed, V, O);
value_from(T, V, _O) -> {ok, scalar_from(T, V)}.

enum_from(_Mod, 'google.protobuf.NullValue', _C, null, _O) -> {ok, 'NULL_VALUE'};
enum_from(Mod, E, _Closed, V, O) when is_binary(V) ->
    Known = try binary_to_existing_atom(V) of
                A -> try Mod:enum_value(E, A), {ok, A} catch error:_ -> error end
            catch error:_ -> error
            end,
    case {Known, maps:get(ignore_unknown, O, false)} of
        {{ok, _} = R, _} -> R;
        {error, true} -> skip;
        {error, false} -> fail(unknown_enum_value, #{enum => E, value => V})
    end;
enum_from(Mod, E, Closed, V, O) when is_integer(V) ->
    I = check_int(int32, V),
    case Mod:enum_symbol(E, I) of
        A when is_atom(A) -> {ok, A};
        _ when not Closed -> {ok, I};
        _ ->
            case maps:get(ignore_unknown, O, false) of
                true -> skip;
                false -> fail(unknown_enum_value, #{enum => E, value => V})
            end
    end;
enum_from(_Mod, E, _Closed, V, _O) ->
    fail(bad_enum, #{enum => E, value => V}).

scalar_from(T, V) when T =:= int32; T =:= sint32; T =:= sfixed32; T =:= uint32; T =:= fixed32;
                       T =:= int64; T =:= sint64; T =:= sfixed64; T =:= uint64; T =:= fixed64 ->
    check_int(T, to_int(T, V));
scalar_from(T, V) when T =:= float; T =:= double ->
    F = to_float(V),
    case T of
        float when is_float(F) ->
            %% 超出 float32 范围的值会舍入成无穷大
            case <<F:32/float>> of
                <<_:1, 255:8, _:23>> -> fail(out_of_range, #{type => float, value => V});
                _ -> F
            end;
        _ -> F
    end;
scalar_from(bool, V) when is_boolean(V) -> V;
scalar_from(string, V) when is_binary(V) -> V;
scalar_from(bytes, V) when is_binary(V) -> base64_decode(V);
scalar_from(T, V) -> fail(bad_value, #{type => T, value => V}).

to_int(_T, V) when is_integer(V) -> V;
to_int(T, V) when is_float(V) ->
    case V == trunc(V) andalso abs(V) < 1.8446744073709552e19 of
        true -> trunc(V);
        false -> fail(bad_value, #{type => T, value => V})
    end;
to_int(T, V) when is_binary(V) ->
    case catch binary_to_integer(V) of
        I when is_integer(I) -> I;
        _ ->
            %% 引号里的数也可以写成 1e5、1.0 这样的形式
            case number_in_string(V) of
                {ok, N} -> to_int(T, N);
                error -> fail(bad_value, #{type => T, value => V})
            end
    end;
to_int(T, V) -> fail(bad_value, #{type => T, value => V}).

number_in_string(S) ->
    case re:run(S, "^-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][-+]?[0-9]+)?$", [{capture, none}]) of
        match -> try {ok, json:decode(S)} catch error:_ -> error end;
        nomatch -> error
    end.

check_int(T, I) ->
    {Lo, Hi} = case T of
                   _ when T =:= int32; T =:= sint32; T =:= sfixed32 -> {-16#80000000, 16#7FFFFFFF};
                   _ when T =:= uint32; T =:= fixed32 -> {0, 16#FFFFFFFF};
                   _ when T =:= uint64; T =:= fixed64 -> {0, 16#FFFFFFFFFFFFFFFF};
                   _ -> {-16#8000000000000000, 16#7FFFFFFFFFFFFFFF}
               end,
    case I >= Lo andalso I =< Hi of
        true -> I;
        false -> fail(out_of_range, #{type => T, value => I})
    end.

to_float(V) when is_float(V) -> V;
to_float(V) when is_integer(V) ->
    try float(V) catch error:badarg -> fail(out_of_range, #{value => V}) end;
to_float(<<"NaN">>) -> nan;
to_float(<<"Infinity">>) -> infinity;
to_float(<<"-Infinity">>) -> '-infinity';
to_float(V) when is_binary(V) ->
    case number_in_string(V) of
        {ok, N} -> to_float(N);
        error -> fail(bad_value, #{type => double, value => V})
    end;
to_float(V) -> fail(bad_value, #{type => double, value => V}).

%% 标准与 URL-safe 两种字母表，填充可有可无
base64_decode(V) ->
    Mode = case binary:match(V, [<<"-">>, <<"_">>]) of
               nomatch -> standard;
               _ -> urlsafe
           end,
    Stripped = string:trim(V, trailing, "="),
    try base64:decode(Stripped, #{mode => Mode, padding => false})
    catch error:_ -> fail(bad_base64, #{value => V})
    end.

%%====================================================================
%% Well-known types
%%====================================================================

wkt(N) ->
    lists:member(N, ['google.protobuf.Any', 'google.protobuf.Timestamp', 'google.protobuf.Duration',
                     'google.protobuf.FieldMask', 'google.protobuf.Struct', 'google.protobuf.Value',
                     'google.protobuf.ListValue', 'google.protobuf.Empty'])
        orelse is_map_key(N, ?WRAPPERS).

wkt_to('google.protobuf.Any', _Mod, Msg, O) ->
    case Msg of
        #{type_url := Url} when Url =/= <<>> ->
            {TMod, TName} = any_type(Url),
            Inner = as_map(TMod, TMod:decode_msg(maps:get(value, Msg, <<>>), TName), TName),
            case special(TName) of
                true -> #{<<"@type">> => Url, <<"value">> => wkt_to(TName, TMod, Inner, O)};
                false -> (plain_to(TMod, Inner, TName, O))#{<<"@type">> => Url}
            end;
        #{} -> #{}
    end;
wkt_to('google.protobuf.Timestamp', _Mod, Msg, _O) ->
    bpb_wkt:format_timestamp(maps:get(seconds, Msg, 0), maps:get(nanos, Msg, 0));
wkt_to('google.protobuf.Duration', _Mod, Msg, _O) ->
    bpb_wkt:format_duration(maps:get(seconds, Msg, 0), maps:get(nanos, Msg, 0));
wkt_to('google.protobuf.FieldMask', _Mod, Msg, _O) ->
    iolist_to_binary(lists:join(",", [bpb_wkt:snake_to_camel(P) || P <- maps:get(paths, Msg, [])]));
wkt_to('google.protobuf.Struct', _Mod, Msg, O) ->
    maps:map(fun(_, V) -> wkt_to('google.protobuf.Value', x, V, O) end, maps:get(fields, Msg, #{}));
wkt_to('google.protobuf.ListValue', _Mod, Msg, O) ->
    [wkt_to('google.protobuf.Value', x, V, O) || V <- maps:get(values, Msg, [])];
wkt_to('google.protobuf.Value', _Mod, Msg, O) ->
    case Msg of
        #{kind := {null_value, _}} -> null;
        #{kind := {number_value, N}} when is_float(N) -> N;
        #{kind := {number_value, N}} when is_integer(N) -> float(N);
        #{kind := {number_value, N}} -> fail(bad_value, #{type => 'google.protobuf.Value', value => N});
        #{kind := {string_value, S}} -> S;
        #{kind := {bool_value, B}} -> B;
        #{kind := {struct_value, S}} -> wkt_to('google.protobuf.Struct', x, S, O);
        #{kind := {list_value, L}} -> wkt_to('google.protobuf.ListValue', x, L, O);
        #{} -> fail(value_not_set, #{type => 'google.protobuf.Value'})
    end;
wkt_to('google.protobuf.Empty', _Mod, _Msg, _O) ->
    #{};
wkt_to(Wrapper, _Mod, Msg, _O) ->
    T = maps:get(Wrapper, ?WRAPPERS),
    scalar_to(T, maps:get(value, Msg, zero(T))).

zero(T) when T =:= float; T =:= double -> +0.0;
zero(bool) -> false;
zero(T) when T =:= string; T =:= bytes -> <<>>;
zero(_) -> 0.

wkt_from('google.protobuf.Any', _Mod, T, O) when is_map(T) ->
    case maps:take(<<"@type">>, T) of
        error when map_size(T) =:= 0 -> #{};
        error -> fail(any_without_type, #{});
        {Url, Rest} when is_binary(Url) ->
            {TMod, TName} = any_type(Url),
            Inner = case special(TName) of
                        true ->
                            case maps:keys(Rest) of
                                [<<"value">>] -> wkt_from(TName, TMod, maps:get(<<"value">>, Rest), O);
                                [] -> wkt_from(TName, TMod, empty_of(TName), O);
                                _ -> fail(bad_any, #{type_url => Url})
                            end;
                        false -> plain_from(TMod, Rest, TName, O)
                    end,
            #{type_url => Url, value => iolist_to_binary(TMod:encode_msg(Inner, TName))};
        {Url, _} -> fail(bad_any, #{type_url => Url})
    end;
wkt_from('google.protobuf.Timestamp', _Mod, T, _O) when is_binary(T) ->
    case bpb_wkt:parse_timestamp(T) of
        {ok, S, N} -> #{seconds => S, nanos => N};
        error -> fail(bad_timestamp, #{value => T})
    end;
wkt_from('google.protobuf.Duration', _Mod, T, _O) when is_binary(T) ->
    case bpb_wkt:parse_duration(T) of
        {ok, S, N} -> #{seconds => S, nanos => N};
        error -> fail(bad_duration, #{value => T})
    end;
wkt_from('google.protobuf.FieldMask', _Mod, T, _O) when is_binary(T) ->
    Paths = [case bpb_wkt:camel_to_snake(P) of
                 {ok, S} -> S;
                 error -> fail(bad_field_mask, #{value => T})
             end || P <- binary:split(T, <<",">>, [global]), P =/= <<>>],
    #{paths => Paths};
wkt_from('google.protobuf.Struct', _Mod, T, O) when is_map(T) ->
    #{fields => maps:map(fun(_, V) -> wkt_from('google.protobuf.Value', x, V, O) end, T)};
wkt_from('google.protobuf.ListValue', _Mod, T, O) when is_list(T) ->
    #{values => [wkt_from('google.protobuf.Value', x, V, O) || V <- T]};
wkt_from('google.protobuf.Value', _Mod, T, O) ->
    #{kind => case T of
                  null -> {null_value, 'NULL_VALUE'};
                  _ when is_boolean(T) -> {bool_value, T};
                  _ when is_number(T) -> {number_value, to_float(T)};
                  _ when is_binary(T) -> {string_value, T};
                  _ when is_map(T) -> {struct_value, wkt_from('google.protobuf.Struct', x, T, O)};
                  _ when is_list(T) -> {list_value, wkt_from('google.protobuf.ListValue', x, T, O)}
              end};
wkt_from('google.protobuf.Empty', _Mod, T, O) when is_map(T) ->
    case map_size(T) =:= 0 orelse maps:get(ignore_unknown, O, false) of
        true -> #{};
        false -> fail(unknown_field, #{message => 'google.protobuf.Empty'})
    end;
wkt_from(Name, _Mod, T, _O) when is_map_key(Name, ?WRAPPERS) ->
    #{value => scalar_from(maps:get(Name, ?WRAPPERS), T)};
wkt_from(Name, _Mod, T, _O) ->
    fail(bad_value, #{type => Name, value => T}).

%% 在 Any 里用 "value" 承载的类型；Empty 的 JSON 就是普通对象，字段内联
special('google.protobuf.Empty') -> false;
special(N) -> wkt(N).

%% Any 里 WKT 没有 "value" 时（如空的 Empty）
empty_of('google.protobuf.Empty') -> #{};
empty_of('google.protobuf.Struct') -> #{};
empty_of(Name) -> fail(bad_any, #{type => Name}).

%% type URL 最后一个 '/' 之后是消息全名
any_type(Url) ->
    Name = lists:last(binary:split(Url, <<"/">>, [global])),
    Atom = try binary_to_existing_atom(Name) catch error:badarg -> fail(unknown_any_type, #{type_url => Url}) end,
    case bpb_registry:lookup(Atom) of
        {ok, Mod} -> {Mod, Atom};
        error -> fail(unknown_any_type, #{type_url => Url})
    end.

%%====================================================================

opts(L) when is_list(L) ->
    maps:from_list([case X of {K, V} -> {K, V}; K -> {K, true} end || X <- L]);
opts(M) when is_map(M) -> M.

-spec fail(atom(), map()) -> no_return().
fail(Why, Ctx) -> erlang:error({protobuf_json, Why, Ctx}).
