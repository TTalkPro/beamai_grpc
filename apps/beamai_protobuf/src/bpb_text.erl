-module(bpb_text).
-moduledoc """
protobuf 文本格式（designs/protobuf-runtime.md §6，规则按 protobuf.dev 的 Text Format Language
Specification，以 conformance 的 text format 套件为准）。

生成模块的 `to_text/2,3`、`from_text/2,3` 转调这里；字段元数据与 JSON 共用 `'$json'/1`
（group 式字段多一个 `text`，保留字段名在消息元数据的 `reserved` 里）。

```erlang
Text = iolist_to_binary(Mod:to_text(Msg, 'pkg.Msg')),
Msg = Mod:from_text(Text, 'pkg.Msg').
```

输出选项：

- `single_line`：输出成一行（字段之间一个空格）；缺省每个字段一行、缩进两格；
- `print_unknown`：未知字段按字段号输出（`1001: 5`、`1002: "x"`、`1003 { ... }`），缺省不输出。
  这样的输出只能由允许字段号的解析器读回（例如 C++ 的 `AllowFieldNumber`），本模块不接受字段号。

解析：

- 字段名按 .proto 原名；group 式字段（proto2 group、editions 里与类型同名的 DELIMITED 字段）
  也接受类型名（`Data { ... }`）；扩展写成 `[pkg.ext]`，Any 可以展开成
  `[type.googleapis.com/pkg.Msg] { ... }`；
- 消息值前的冒号可省，`{ }` 与 `< >` 都接受；repeated 字段可以多次出现，也可以写成列表 `[a, b]`；
- 字段之间可以有一个 `,` 或 `;`；`#` 到行尾是注释；
- 非 repeated 字段出现两次、同一个 oneof 出现两个成员、未知字段名都报错；保留字段名的值跳过；
- 整数接受十进制、`0x` 十六进制、`0` 开头八进制，超范围报错；浮点接受 `f` 后缀、`inf` /
  `infinity` / `nan`（不分大小写），溢出得到无穷大，float 字段按 float32 舍入；
- 字符串可以相邻拼接，支持 C 风格转义与 `\u` / `\U`（代理项与超出 U+10FFFF 报错），
  string 字段要求合法 UTF-8。

结果的形状与 `decode_msg` 相同（经二进制往返一次）。错误抛 `error({protobuf_text, Reason, Context})`。
""".

-export([to_text/4, from_text/4]).

%%====================================================================
%% 消息 → 文本
%%====================================================================

-doc "消息 → 文本。".
-spec to_text(module(), map(), atom(), list() | map()) -> iodata().
to_text(Mod, Msg, Name, Opts) ->
    O = opts(Opts),
    Lines = msg_lines(Mod, Msg, Name, 0, O),
    case maps:get(single_line, O, false) of
        true -> lists:join(" ", [L || {_, L} <- Lines]);
        false -> [[lists:duplicate(2 * D, $\s), L, $\n] || {D, L} <- Lines]
    end.

msg_lines(Mod, Msg, Name, D, O) when is_map(Msg) ->
    #{fields := Fs, oneof := OM} = Mod:'$json'(Name),
    Fields = lists:append([field_lines(F, V, D, O)
                           || F <- Fs, {ok, V} <- [field_value(F, Msg, OM)], emit(F, V)]),
    Fields ++ ext_lines(Msg, Name, D, O) ++ unknown_lines(Msg, D, O);
msg_lines(_Mod, Msg, Name, _D, _O) ->
    fail(not_a_map, #{message => Name, value => Msg}).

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

emit(#{type := {map, _, _}}, V) -> V =/= #{};
emit(#{label := repeated}, V) -> V =/= [];
emit(#{presence := explicit}, _V) -> true;
emit(#{oneof := OO}, _V) when OO =/= none -> true;
emit(#{type := T}, V) -> not is_zero(T, V).

is_zero({enum, Mod, E, _}, V) -> V =:= 0 orelse (is_atom(V) andalso Mod:enum_value(E, V) =:= 0);
is_zero({message, _, _}, _V) -> false;
%% -0.0 不等于零值（要输出）
is_zero(T, V) when T =:= float; T =:= double -> V =:= 0 orelse V =:= +0.0;
is_zero(bool, V) -> V =:= false;
is_zero(T, V) when T =:= string; T =:= bytes -> V =:= <<>>;
is_zero(_T, V) -> V =:= 0.

field_lines(#{type := {map, KT, VT}} = F, V, D, O) when is_map(V) ->
    lists:append([[{D, [fname(F), " {"]}, {D + 1, ["key: ", value_text(KT, K)]}]
                  ++ one(#{name => value, type => VT}, X, D + 1, O)
                  ++ [{D, "}"}]
                  || {K, X} <- lists:sort(maps:to_list(V))]);
field_lines(#{label := repeated} = F, V, D, O) when is_list(V) ->
    lists:append([one(F, X, D, O) || X <- V]);
field_lines(F, V, D, O) ->
    one(F, V, D, O).

one(#{type := {message, M2, N2}} = F, V, D, O) ->
    [{D, [fname(F), " {"]}] ++ msg_lines(M2, V, N2, D + 1, O) ++ [{D, "}"}];
one(#{type := T} = F, V, D, _O) ->
    [{D, [fname(F), ": ", value_text(T, V)]}].

fname(#{text := T}) -> T;
fname(#{name := N}) -> atom_to_binary(N).

value_text({enum, Mod, E, _}, V) when is_integer(V) ->
    case Mod:enum_symbol(E, V) of
        A when is_atom(A) -> atom_to_binary(A);
        _ -> integer_to_binary(V)
    end;
value_text({enum, _Mod, _E, _}, V) when is_atom(V) -> atom_to_binary(V);
value_text(T, V) when T =:= float; T =:= double ->
    case V of
        infinity -> <<"inf">>;
        '-infinity' -> <<"-inf">>;
        nan -> <<"nan">>;
        _ when is_integer(V) -> integer_to_binary(V);
        _ -> float_to_binary(V, [short])
    end;
value_text(bool, true) -> <<"true">>;
value_text(bool, false) -> <<"false">>;
value_text(T, V) when T =:= string; T =:= bytes -> quote(V);
value_text(_T, V) when is_integer(V) -> integer_to_binary(V);
value_text(T, V) -> fail(bad_value, #{type => T, value => V}).

quote(B) -> [$", [esc(C) || <<C>> <= B], $"].

esc($") -> "\\\"";
esc($\\) -> "\\\\";
esc($\n) -> "\\n";
esc($\r) -> "\\r";
esc($\t) -> "\\t";
esc(C) when C >= 32, C =< 126 -> C;
esc(C) -> [$\\, $0 + (C bsr 6), $0 + ((C bsr 3) band 7), $0 + (C band 7)].

%% 扩展按字段号排在普通字段之后，写成 [pkg.ext]；注册表里找不到定义的跳过
ext_lines(#{'$extensions' := X} = Msg, Name, D, O) ->
    lists:append([case bpb_registry:lookup_ext(Name, N) of
                      {ok, #{name := XN, module := XMod}} ->
                          #{fields := [#{json := J} = F]} = XMod:'$json'(XN),
                          V = bpb_ext:get(Msg, XN),
                          case V =:= undefined orelse not emit(F, V) of
                              true -> [];
                              false -> field_lines(F#{text => J}, V, D, O)
                          end;
                      error -> []
                  end || N <- lists:sort(maps:keys(X))]);
ext_lines(_Msg, _Name, _D, _O) ->
    [].

%% 未知字段：长度前缀的值能完整解析成字段时按嵌套消息输出（与 C++ 相同），否则按字节串
unknown_lines(#{'$unknown' := U}, D, #{print_unknown := true}) when is_binary(U), U =/= <<>> ->
    unknown_fields(bpb_unknown:fields(U), D);
unknown_lines(_Msg, _D, _O) ->
    [].

unknown_fields(Fs, D) ->
    lists:append([unknown_field(N, V, D) || {N, V} <- Fs]).

unknown_field(N, {varint, V}, D) -> [{D, [integer_to_binary(N), ": ", integer_to_binary(V)]}];
unknown_field(N, {i32, <<V:32/little>>}, D) -> [{D, [integer_to_binary(N), ": ", hex(V, 8)]}];
unknown_field(N, {i64, <<V:64/little>>}, D) -> [{D, [integer_to_binary(N), ": ", hex(V, 16)]}];
unknown_field(N, {group, B}, D) ->
    [{D, [integer_to_binary(N), " {"]}] ++ unknown_fields(bpb_unknown:fields(B), D + 1) ++ [{D, "}"}];
unknown_field(N, {len, B}, D) ->
    case nested(B) of
        {ok, Fs} -> [{D, [integer_to_binary(N), " {"]}] ++ unknown_fields(Fs, D + 1) ++ [{D, "}"}];
        error -> [{D, [integer_to_binary(N), ": ", quote(B)]}]
    end.

nested(<<>>) -> error;
nested(B) ->
    try bpb_unknown:fields(B) of
        Fs -> {ok, Fs}
    catch _:_ -> error
    end.

hex(V, W) -> ["0x", string:pad(integer_to_list(V, 16), W, leading, $0)].

%%====================================================================
%% 文本 → 消息
%%====================================================================

-doc "文本 → 消息（形状与 `decode_msg` 的结果相同）。".
-spec from_text(module(), iodata(), atom(), list() | map()) -> map().
from_text(Mod, Text, Name, Opts) ->
    _ = opts(Opts),
    Bin = case unicode:characters_to_binary(Text) of
              B when is_binary(B) -> B;
              _ -> fail(invalid_utf8, #{})
          end,
    {Msg, <<>>} = body(meta(Mod, Name), Bin, eof),
    try as_map(Mod, Mod:decode_msg(iolist_to_binary(Mod:encode_msg(Msg, Name)), Name), Name)
    catch
        error:{protobuf_encode, Why, Ctx} -> fail(Why, Ctx);
        error:{protobuf_decode, Why, Ctx} -> fail(Why, Ctx)
    end.

as_map(_Mod, Msg, _Name) when is_map(Msg) -> Msg;
as_map(Mod, Msg, Name) -> Mod:'$to_map'(Msg, Name).

meta(Mod, Name) ->
    #{fields := Fs} = J = Mod:'$json'(Name),
    Index = maps:from_list(lists:append([[{atom_to_binary(N), F}
                                          | [{T, F} || #{text := T} <- [F]]]
                                         || #{name := N} = F <- Fs])),
    J#{mod => Mod, name => Name, index => Index}.

%% map entry 当作只有 key / value 两个字段的消息
entry_meta(KT, VT) ->
    K = #{name => key, label => single, presence => explicit, oneof => none, type => KT},
    V = #{name => value, label => single, presence => explicit, oneof => none, type => VT},
    #{fields => [K, V], oneof => tagged, name => map_entry, index => #{<<"key">> => K, <<"value">> => V}}.

%% 读字段直到 End（eof / $} / $>），返回 {消息, 剩余输入}
body(Meta, Bin, End) ->
    body(Meta, Bin, End, #{}, #{}).

body(#{name := Name} = Meta, Bin, End, Acc, XAcc) ->
    case next(Bin) of
        {eof, R} when End =:= eof -> {finish_exts(Acc, XAcc), R};
        {eof, _} -> fail(unexpected_eof, #{message => Name});
        {{sym, End}, R} -> {finish_exts(Acc, XAcc), R};
        {{id, FN}, R} ->
            case Meta of
                #{index := #{FN := F}} ->
                    {Acc1, R1} = field(F, Meta, R, Acc),
                    body(Meta, sep(R1), End, Acc1, XAcc);
                #{} ->
                    case lists:member(FN, maps:get(reserved, Meta, [])) of
                        true -> body(Meta, sep(skip_field(R)), End, Acc, XAcc);
                        false -> fail(unknown_field, #{message => Name, field => FN})
                    end
            end;
        {{sym, $[}, R} ->
            {BName, R1} = bracket(R),
            case binary:match(BName, <<"/">>) of
                nomatch ->
                    {XAcc1, R2} = ext_field(BName, Meta, R1, XAcc),
                    body(Meta, sep(R2), End, Acc, XAcc1);
                _ ->
                    {Acc1, R2} = any_field(BName, Meta, R1, Acc),
                    body(Meta, sep(R2), End, Acc1, XAcc)
            end;
        {Tok, _} -> fail(unexpected_token, #{message => Name, token => Tok})
    end.

%% 字段后可以有一个 , 或 ;
sep(Bin) ->
    case next(Bin) of
        {{sym, C}, R} when C =:= $,; C =:= $; -> R;
        _ -> Bin
    end.

finish_exts(Acc, XAcc) ->
    Acc1 = maps:filter(fun(K, _) -> not is_tuple(K) end, Acc),
    maps:fold(fun(XN, V, A) -> bpb_ext:set(A, XN, V) end, Acc1, XAcc).

%% 一个字段：名字之后的部分
field(#{name := N} = F, #{oneof := OM, name := Name}, Bin, Acc) ->
    {Vals, R} = values(F, Bin, Name),
    {store(F, Vals, Acc, OM, Name, N), R}.

%% 读出字段的值（列表语法给出多个），返回 {[值], 剩余}
values(#{type := T, label := L, name := N} = F, Bin, Name) ->
    IsMsg = case T of
                {message, _, _} -> true;
                {map, _, _} -> true;
                _ -> false
            end,
    R1 = case {IsMsg, next(Bin)} of
             {_, {{sym, $:}, R0}} -> R0;
             {true, _} -> Bin;
             {false, {Tok, _}} -> fail(expected_colon, #{message => Name, field => N, token => Tok})
         end,
    Repeated = L =:= repeated orelse is_tuple(T) andalso element(1, T) =:= map,
    case next(R1) of
        {{sym, $[}, R2} when Repeated -> list(F, R2, Name);
        {{sym, $[}, _} -> fail(list_for_singular_field, #{message => Name, field => N});
        _ -> {V, R3} = value(F, R1, Name), {[V], R3}
    end.

list(F, Bin, Name) ->
    case next(Bin) of
        {{sym, $]}, R} -> {[], R};
        _ -> list_items(F, Bin, Name, [])
    end.

list_items(F, Bin, Name, Acc) ->
    {V, R} = value(F, Bin, Name),
    case next(R) of
        {{sym, $,}, R1} -> list_items(F, R1, Name, [V | Acc]);
        {{sym, $]}, R1} -> {lists:reverse([V | Acc]), R1};
        {Tok, _} -> fail(unexpected_token, #{message => Name, token => Tok})
    end.

value(#{type := {map, KT, VT}}, Bin, Name) ->
    {E, R} = message(entry_meta(KT, VT), Bin, Name),
    {{maps:get(key, E, zero(KT)), maps:get(value, E, zero(VT))}, R};
value(#{type := {message, M2, N2}}, Bin, Name) ->
    message(meta(M2, N2), Bin, Name);
value(#{type := T, name := N}, Bin, Name) ->
    try scalar(T, Bin)
    catch throw:{bad, Why, Tok} -> fail(Why, #{message => Name, field => N, token => Tok})
    end.

message(Meta, Bin, Name) ->
    case next(Bin) of
        {{sym, ${}, R} -> body(Meta, R, $});
        {{sym, $<}, R} -> body(Meta, R, $>);
        {Tok, _} -> fail(expected_message, #{message => Name, token => Tok})
    end.

zero({message, _, _}) -> #{};
zero({enum, _, _, _}) -> 0;
zero(T) when T =:= float; T =:= double -> 0.0;
zero(bool) -> false;
zero(T) when T =:= string; T =:= bytes -> <<>>;
zero(_) -> 0.

%% 写进累加器：非 repeated 只能出现一次，oneof 只能有一个成员
store(#{type := {map, _, _}}, Vals, Acc, _OM, _Name, N) ->
    Acc#{N => lists:foldl(fun({K, V}, M) -> M#{K => V} end, maps:get(N, Acc, #{}), Vals)};
store(#{label := repeated}, Vals, Acc, _OM, _Name, N) ->
    Acc#{N => maps:get(N, Acc, []) ++ Vals};
store(#{oneof := OO}, [V], Acc, tagged, Name, N) when OO =/= none ->
    is_map_key(OO, Acc) andalso fail(oneof_conflict, #{message => Name, oneof => OO, field => N}),
    Acc#{OO => {N, V}};
store(#{oneof := OO}, [V], Acc, flat, Name, N) when OO =/= none ->
    is_map_key(N, Acc) andalso fail(duplicate_field, #{message => Name, field => N}),
    maps:is_key({'$oneof', OO}, Acc) andalso fail(oneof_conflict, #{message => Name, oneof => OO, field => N}),
    %% 标记在收尾前去掉（见 strip_marks/1）
    Acc#{N => V, {'$oneof', OO} => true};
store(_F, [V], Acc, _OM, Name, N) ->
    is_map_key(N, Acc) andalso fail(duplicate_field, #{message => Name, field => N}),
    Acc#{N => V}.

%% 扩展 [pkg.ext]
ext_field(BName, #{name := Name}, Bin, XAcc) ->
    valid_name(BName) orelse fail(unknown_extension, #{message => Name, extension => BName}),
    Def = try binary_to_existing_atom(BName) of
              XN -> bpb_registry:lookup_ext_name(XN)
          catch error:badarg -> error
          end,
    case Def of
        {ok, #{extendee := Name, name := XN2, module := XMod}} ->
            #{fields := [F]} = XMod:'$json'(XN2),
            {Vals, R} = values(F, Bin, Name),
            case F of
                #{label := repeated} -> {XAcc#{XN2 => maps:get(XN2, XAcc, []) ++ Vals}, R};
                #{} ->
                    [V] = Vals,
                    is_map_key(XN2, XAcc) andalso fail(duplicate_field, #{message => Name, field => BName}),
                    {XAcc#{XN2 => V}, R}
            end;
        _ -> fail(unknown_extension, #{message => Name, extension => BName})
    end.

valid_name(B) ->
    B =/= <<>> andalso lists:all(fun(C) -> C =:= $. orelse C =:= $_ orelse is_alnum(C) end,
                                 binary_to_list(B)).

%% 展开的 Any：[前缀/类型全名] { ... }
any_field(BName, #{name := Name}, Bin, Acc) ->
    Name =:= 'google.protobuf.Any' orelse fail(unknown_extension, #{message => Name, extension => BName}),
    (is_map_key(type_url, Acc) orelse is_map_key(value, Acc))
        andalso fail(duplicate_field, #{message => Name, field => type_url}),
    {Prefix, TypeName} = split_last(BName),
    valid_url_prefix(Prefix) orelse fail(bad_type_url, #{type_url => BName}),
    {TMod, TName} = case valid_name(TypeName) andalso
                             (try binary_to_existing_atom(TypeName) catch error:badarg -> undefined end) of
                        A when is_atom(A), A =/= undefined, A =/= false ->
                            case bpb_registry:lookup(A) of
                                {ok, M} -> {M, A};
                                error -> fail(unknown_type, #{type_url => BName})
                            end;
                        _ -> fail(unknown_type, #{type_url => BName})
                    end,
    R1 = case next(Bin) of
             {{sym, $:}, R0} -> R0;
             _ -> Bin
         end,
    {Inner, R2} = message(meta(TMod, TName), R1, Name),
    {Acc#{type_url => BName, value => iolist_to_binary(TMod:encode_msg(Inner, TName))}, R2}.

split_last(B) ->
    {Pos, _} = lists:last(binary:matches(B, <<"/">>)),
    {binary_part(B, 0, Pos), binary_part(B, Pos + 1, byte_size(B) - Pos - 1)}.

%% URL 前缀：RFC 3986 的路径字符，% 后必须是两位十六进制
valid_url_prefix(<<>>) -> false;
valid_url_prefix(P) -> url_chars(P).

url_chars(<<>>) -> true;
url_chars(<<$%, A, B, R/binary>>) -> is_hex(A) andalso is_hex(B) andalso url_chars(R);
url_chars(<<$%, _/binary>>) -> false;
url_chars(<<C, R/binary>>) ->
    (is_alnum(C) orelse lists:member(C, "-._~!$&'()*+,;=:@/")) andalso url_chars(R).

%% 保留字段名：值的形状任意，跳过
skip_field(Bin) ->
    case next(Bin) of
        {{sym, $:}, R} -> skip_value(R);
        _ -> skip_value(Bin)
    end.

skip_value(Bin) ->
    case next(Bin) of
        {{sym, C}, R} when C =:= ${; C =:= $<; C =:= $[ -> skip_balanced(R, 1);
        {{sym, $-}, R} -> element(2, next(R));
        {{str, _}, R} -> skip_strs(R);
        {{sym, _} = Tok, _} -> fail(unexpected_token, #{token => Tok});
        {eof, _} -> fail(unexpected_eof, #{});
        {_, R} -> R
    end.

skip_strs(Bin) ->
    case next(Bin) of
        {{str, _}, R} -> skip_strs(R);
        _ -> Bin
    end.

skip_balanced(Bin, 0) -> Bin;
skip_balanced(Bin, N) ->
    case next(Bin) of
        {{sym, C}, R} when C =:= ${; C =:= $<; C =:= $[ -> skip_balanced(R, N + 1);
        {{sym, C}, R} when C =:= $}; C =:= $>; C =:= $] -> skip_balanced(R, N - 1);
        {eof, _} -> fail(unexpected_eof, #{});
        {_, R} -> skip_balanced(R, N)
    end.

%%--------------------------------------------------------------------
%% 标量值

scalar(T, Bin) when T =:= int32; T =:= sint32; T =:= sfixed32 -> int(Bin, -16#80000000, 16#7FFFFFFF);
scalar(T, Bin) when T =:= int64; T =:= sint64; T =:= sfixed64 ->
    int(Bin, -16#8000000000000000, 16#7FFFFFFFFFFFFFFF);
scalar(T, Bin) when T =:= uint32; T =:= fixed32 -> uint(Bin, 16#FFFFFFFF);
scalar(T, Bin) when T =:= uint64; T =:= fixed64 -> uint(Bin, 16#FFFFFFFFFFFFFFFF);
scalar(double, Bin) -> float_value(Bin);
scalar(float, Bin) ->
    {V, R} = float_value(Bin),
    {f32(V), R};
scalar(bool, Bin) ->
    case next(Bin) of
        {{id, B}, R} when B =:= <<"true">>; B =:= <<"True">>; B =:= <<"t">> -> {true, R};
        {{id, B}, R} when B =:= <<"false">>; B =:= <<"False">>; B =:= <<"f">> -> {false, R};
        {{int, 10, <<"1">>}, R} -> {true, R};
        {{int, 10, <<"0">>}, R} -> {false, R};
        {Tok, _} -> throw({bad, bad_value, Tok})
    end;
scalar(string, Bin) ->
    {S, R} = strs(Bin),
    bpb_utf8:valid(S) orelse throw({bad, invalid_utf8, S}),
    {S, R};
scalar(bytes, Bin) ->
    strs(Bin);
scalar({enum, Mod, E, Closed}, Bin) ->
    case next(Bin) of
        {{id, B}, R} ->
            A = try binary_to_existing_atom(B) catch error:badarg -> throw({bad, unknown_enum_value, B}) end,
            try Mod:enum_value(E, A) of
                _ -> {A, R}
            catch error:_ -> throw({bad, unknown_enum_value, B})
            end;
        _ ->
            {I, R} = int(Bin, -16#80000000, 16#7FFFFFFF),
            case Mod:enum_symbol(E, I) of
                A when is_atom(A) -> {A, R};
                _ when Closed -> throw({bad, unknown_enum_value, I});
                _ -> {I, R}
            end
    end.

int(Bin, Lo, Hi) ->
    {Neg, R1} = minus(Bin),
    case next(R1) of
        {{int, Base, Ds}, R} ->
            I0 = binary_to_integer(Ds, Base),
            I = case Neg of true -> -I0; false -> I0 end,
            I >= Lo andalso I =< Hi orelse throw({bad, out_of_range, I}),
            {I, R};
        {Tok, _} -> throw({bad, bad_value, Tok})
    end.

uint(Bin, Hi) ->
    case next(Bin) of
        {{int, Base, Ds}, R} ->
            I = binary_to_integer(Ds, Base),
            I =< Hi orelse throw({bad, out_of_range, I}),
            {I, R};
        {Tok, _} -> throw({bad, bad_value, Tok})
    end.

minus(Bin) ->
    case next(Bin) of
        {{sym, $-}, R} -> {true, R};
        _ -> {false, Bin}
    end.

%% 浮点：十进制整数与浮点字面量、inf / infinity / nan；十六进制与八进制不接受
float_value(Bin) ->
    {Neg, R1} = minus(Bin),
    {V, R} = case next(R1) of
                 {{float, I, F, E}, R0} -> {to_double(I, F, E), R0};
                 {{int, 10, Ds}, R0} -> {to_double(Ds, <<>>, 0), R0};
                 {{id, W}, R0} ->
                     case string:lowercase(W) of
                         L when L =:= <<"inf">>; L =:= <<"infinity">> -> {infinity, R0};
                         <<"nan">> -> {nan, R0};
                         _ -> throw({bad, bad_value, W})
                     end;
                 {Tok, _} -> throw({bad, bad_value, Tok})
             end,
    {case Neg of true -> neg(V); false -> V end, R}.

neg(infinity) -> '-infinity';
neg(nan) -> nan;
neg(X) when X == 0 -> -0.0;
neg(X) -> -X.

%% 十进制有效数字 + 指数 → double；指数很大时直接给无穷大 / 零
to_double(IntDs, FracDs, Exp0) ->
    Ds = strip_zeros(<<IntDs/binary, FracDs/binary>>),
    Exp = Exp0 - byte_size(FracDs),
    Mag = byte_size(Ds) + Exp,
    if
        Ds =:= <<>> -> 0.0;
        Mag > 400 -> infinity;
        Mag < -400 -> 0.0;
        true ->
            <<D1, Rest/binary>> = Ds,
            Frac = case Rest of <<>> -> <<"0">>; _ -> Rest end,
            E2 = Exp + byte_size(Ds) - 1,
            S = <<D1, $., Frac/binary, $e, (integer_to_binary(E2))/binary>>,
            try binary_to_float(S)
            catch error:badarg when E2 > 0 -> infinity;
                  error:badarg -> 0.0
            end
    end.

strip_zeros(<<$0, R/binary>>) -> strip_zeros(R);
strip_zeros(B) -> B.

%% float 字段：按 float32 舍入，超出范围成为无穷大
f32(V) when is_float(V), abs(V) < 7.0e-46 ->
    case V < 0 orelse (V == 0 andalso <<V/float>> =:= <<(-0.0)/float>>) of
        true -> -0.0;
        false -> 0.0
    end;
f32(V) when is_float(V) ->
    try <<X:32/float>> = <<V:32/float>>, X
    catch error:_ when V > 0 -> infinity;
          error:_ -> '-infinity'
    end;
f32(V) -> V.

strs(Bin) ->
    case next(Bin) of
        {{str, S}, R} -> strs(R, S);
        {Tok, _} -> throw({bad, expected_string, Tok})
    end.

strs(Bin, Acc) ->
    case next(Bin) of
        {{str, S}, R} -> strs(R, <<Acc/binary, S/binary>>);
        _ -> {Acc, Bin}
    end.

%%--------------------------------------------------------------------
%% 词法：按需取下一个 token

next(Bin) ->
    case skip_ws(Bin) of
        <<>> -> {eof, <<>>};
        <<C, R/binary>> when C =:= $"; C =:= $' -> string(R, C, <<>>);
        <<C, _/binary>> = B when C >= $0, C =< $9 -> number(B);
        <<$., C, _/binary>> = B when C >= $0, C =< $9 -> number(B);
        <<C, _/binary>> = B when C =:= $_; C >= $a, C =< $z; C >= $A, C =< $Z ->
            {Id, R} = take(B, fun is_ident/1),
            {{id, Id}, R};
        <<C, R/binary>> ->
            case lists:member(C, "{}<>[]:,;/-.") of
                true -> {{sym, C}, R};
                false -> fail(unexpected_char, #{char => C})
            end
    end.

skip_ws(<<C, R/binary>>) when C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\r; C =:= $\f; C =:= $\v ->
    skip_ws(R);
skip_ws(<<$#, R/binary>>) ->
    case binary:match(R, <<"\n">>) of
        nomatch -> <<>>;
        {P, 1} -> skip_ws(binary_part(R, P + 1, byte_size(R) - P - 1))
    end;
skip_ws(B) -> B.

take(B, Pred) -> take(B, Pred, 0).

take(B, Pred, N) ->
    case B of
        <<_:N/binary, C, _/binary>> ->
            case Pred(C) of
                true -> take(B, Pred, N + 1);
                false -> split(B, N)
            end;
        _ -> split(B, N)
    end.

split(B, N) -> {binary_part(B, 0, N), binary_part(B, N, byte_size(B) - N)}.

is_ident(C) -> C =:= $_ orelse is_alnum(C).
is_alnum(C) -> (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse (C >= $0 andalso C =< $9).
is_digit(C) -> C >= $0 andalso C =< $9.
is_hex(C) -> is_digit(C) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F).
is_oct(C) -> C >= $0 andalso C =< $7.

%% 数字：0x 十六进制、0 开头八进制、十进制整数、浮点（. / 指数 / f 后缀）；
%% 后面紧跟标识符字符是错误
number(<<$0, X, R/binary>>) when X =:= $x; X =:= $X ->
    {Hs, R1} = take(R, fun is_hex/1),
    Hs =:= <<>> andalso fail(bad_number, #{}),
    {{int, 16, Hs}, no_ident(R1)};
number(B) ->
    {I, R1} = take(B, fun is_digit/1),
    {F, R2, Dot} = case R1 of
                       <<$., AfterDot/binary>> -> {Fr, Rr} = take(AfterDot, fun is_digit/1), {Fr, Rr, true};
                       _ -> {<<>>, R1, false}
                   end,
    {E, R3, HasE} = case R2 of
                        <<EC, AfterE/binary>> when EC =:= $e; EC =:= $E ->
                            {Sign, RS} = case AfterE of
                                             <<$-, Neg/binary>> -> {-1, Neg};
                                             <<$+, Pos/binary>> -> {1, Pos};
                                             _ -> {1, AfterE}
                                         end,
                            {Es, Re} = take(RS, fun is_digit/1),
                            Es =:= <<>> andalso fail(bad_number, #{}),
                            {Sign * binary_to_integer(Es), Re, true};
                        _ -> {0, R2, false}
                    end,
    {Suffix, R4} = case R3 of
                       <<SC, AfterF/binary>> when SC =:= $f; SC =:= $F -> {true, AfterF};
                       _ -> {false, R3}
                   end,
    Octal = byte_size(I) > 1 andalso binary:first(I) =:= $0,
    case Dot orelse HasE orelse Suffix of
        true ->
            Octal andalso not (Dot orelse HasE) andalso fail(bad_number, #{}),
            {{float, I, F, E}, no_ident(R4)};
        false when Octal ->
            lists:all(fun is_oct/1, binary_to_list(I)) orelse fail(bad_number, #{}),
            {{int, 8, I}, no_ident(R4)};
        false ->
            {{int, 10, I}, no_ident(R4)}
    end.

no_ident(<<C, _/binary>>) when C =:= $_; C =:= $.; C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9 ->
    fail(bad_number, #{});
no_ident(R) -> R.

%% 字符串字面量（不能跨行）
string(<<Q, R/binary>>, Q, Acc) -> {{str, Acc}, R};
string(<<$\n, _/binary>>, _Q, _Acc) -> fail(newline_in_string, #{});
string(<<>>, _Q, _Acc) -> fail(unterminated_string, #{});
string(<<$\\, R/binary>>, Q, Acc) ->
    {Bytes, R1} = escape(R),
    string(R1, Q, <<Acc/binary, Bytes/binary>>);
string(<<C, R/binary>>, Q, Acc) -> string(R, Q, <<Acc/binary, C>>).

escape(<<C, R/binary>>) when C =:= $a -> {<<7>>, R};
escape(<<$b, R/binary>>) -> {<<8>>, R};
escape(<<$f, R/binary>>) -> {<<12>>, R};
escape(<<$n, R/binary>>) -> {<<10>>, R};
escape(<<$r, R/binary>>) -> {<<13>>, R};
escape(<<$t, R/binary>>) -> {<<9>>, R};
escape(<<$v, R/binary>>) -> {<<11>>, R};
escape(<<C, R/binary>>) when C =:= $\\; C =:= $'; C =:= $"; C =:= $? -> {<<C>>, R};
escape(<<C, _/binary>> = B) when C >= $0, C =< $7 ->
    {Os, R} = take_n(B, fun is_oct/1, 3),
    V = binary_to_integer(Os, 8),
    V =< 255 orelse fail(bad_escape, #{}),
    {<<V>>, R};
escape(<<X, R/binary>>) when X =:= $x; X =:= $X ->
    {Hs, R1} = take_n(R, fun is_hex/1, 2),
    Hs =:= <<>> andalso fail(bad_escape, #{}),
    {<<(binary_to_integer(Hs, 16))>>, R1};
escape(<<$u, H:4/binary, R/binary>>) -> {code_point(H), R};
escape(<<$U, H:8/binary, R/binary>>) -> {code_point(H), R};
escape(_) -> fail(bad_escape, #{}).

take_n(B, Pred, Max) ->
    {S, _} = take(binary_part(B, 0, min(Max, byte_size(B))), Pred),
    {S, binary_part(B, byte_size(S), byte_size(B) - byte_size(S))}.

code_point(H) ->
    lists:all(fun is_hex/1, binary_to_list(H)) orelse fail(bad_escape, #{}),
    case binary_to_integer(H, 16) of
        V when V >= 16#D800, V =< 16#DFFF -> fail(bad_escape, #{surrogate => V});
        V when V > 16#10FFFF -> fail(bad_escape, #{code_point => V});
        V -> <<V/utf8>>
    end.

%% [...] 里的扩展名 / Any 类型 URL：中间可以有空白和注释，拼起来
bracket(Bin) -> bracket(Bin, <<>>).

bracket(Bin, Acc) ->
    case skip_ws(Bin) of
        <<$], R/binary>> -> {Acc, R};
        <<>> -> fail(unexpected_eof, #{});
        <<C, R/binary>> -> bracket(R, <<Acc/binary, C>>)
    end.

%%--------------------------------------------------------------------

opts(L) when is_list(L) ->
    maps:from_list([case X of {K, V} -> {K, V}; K -> {K, true} end || X <- L]);
opts(M) when is_map(M) -> M.

-spec fail(atom(), map()) -> no_return().
fail(Why, Ctx) -> erlang:error({protobuf_text, Why, Ctx}).
