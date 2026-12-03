-module(bpc_ir).
-moduledoc """
AST → IR（FileDescriptorProto 形态的 map）。

形状约定（与 gpb 以 maps + strings_as_binaries 解码 descriptor.proto 的结果一致，
便于与 protoc 的输出直接比较）：
- 键是 descriptor.proto 里的字段名原子；字符串是 binary；枚举是原子（`'TYPE_INT32'`）；
- 未设置的 optional 字段不出现；repeated 字段总是出现（可能是空列表）；
- 类型名带前导点（`<<".pkg.Msg">>`）。

这一层只做形状上的换算，不查符号表：map entry 与 group 的展开，proto3 optional 合成
oneof，json_name，标量 default_value 的规范化（照 protoc 的格式），范围换算成 descriptor
的写法（消息范围半开、枚举范围闭区间）。

类型名、extendee、rpc 的参数 / 返回类型先**照源码原样**放着（与 protoc 解析器产出的
FileDescriptorProto 相同），由 `bpc_link` 解析成带前导点的全名；具名类型字段此时还没有
`type`，它的 default 放在私有键 `'$default'`（AST 值）里，也由 `bpc_link` 处理。

选项此时还没解释：每个带选项的元素先放一个占位
`options => {pending, OptionsMessage, Scope, [AstOption]}`（带 `{ }` 块却没写选项的方法是
`{pending_empty, OptionsMessage}`），由 `bpc_options` 替换。
""".

-export([build/1, format_double/1, format_float/1, c_escape/1]).

-define(MAX_FIELD, 536870912).          % 字段号上限（半开）
-define(MAX_INT32, 2147483647).

-record(cx, {file :: binary(),
             syntax :: bpc_parse:syntax(),
             diags = [] :: [bpc_diag:diag()]}).

-doc """
为一个文件构建 IR。返回 `{Ir, Diags}`；Diags 只有标量 default 写错的情况（protoc 在解析器
里就报这些，所以调用方应在这里停下）。
""".
-spec build(bpc_imports:entry()) -> {map(), [bpc_diag:diag()]}.
build(#{name := Name, ast := Ast}) ->
    Cx0 = #cx{file = Name, syntax = maps:get(syntax, Ast)},
    Pkg = case maps:get(package, Ast) of undefined -> <<>>; #{name := P} -> P end,
    Imports = maps:get(imports, Ast),
    Deps = [P || #{path := P, modifier := M} <- Imports, M =/= option],
    {Tops, Cx4} = map_acc(fun(D, C) -> top_def(D, Pkg, C) end, maps:get(defs, Ast), Cx0),
    Tops1 = lists:append([case T of L when is_list(L) -> L; _ -> [T] end || T <- Tops]),
    Msgs = lists:append([M || {msgs, M} <- Tops1]),
    Enums = [E || {enum, E} <- Tops1],
    Svcs = [S || {service, S} <- Tops1],
    Exts = lists:append([X || {exts, X} <- Tops1]),
    File = put_list(message_type, Msgs,
           put_list(enum_type, Enums,
           put_list(service, Svcs,
           put_list(extension, Exts,
           put_list(dependency, Deps,
           put_list(public_dependency, indices(public, Imports),
           put_list(weak_dependency, indices(weak, Imports),
           put_list(option_dependency, [P || #{path := P, modifier := option} <- Imports],
           #{name => Name})))))))),
    File1 = case Pkg of <<>> -> File; _ -> File#{package => Pkg} end,
    File2 = case maps:get(syntax, Ast) of
                proto2 -> File1;
                proto3 -> File1#{syntax => <<"proto3">>};
                {edition, E} -> File1#{syntax => <<"editions">>, edition => edition_atom(E)}
            end,
    File3 = pending(File2, 'google.protobuf.FileOptions', Pkg, maps:get(options, Ast)),
    {File3, lists:reverse(Cx4#cx.diags)}.

%% 顶层定义按出现顺序处理；顶层 extend 里 group 的消息进文件的 message_type。
top_def(#{kind := message} = D, Pkg, Cx) ->
    {M, Cx2} = message(D, Pkg, Cx), {{msgs, [M]}, Cx2};
top_def(#{kind := enum} = D, Pkg, Cx) ->
    {E, Cx2} = enum(D, Pkg, Cx), {{enum, E}, Cx2};
top_def(#{kind := service} = D, Pkg, Cx) ->
    {S, Cx2} = service(D, Pkg, Cx), {{service, S}, Cx2};
top_def(#{kind := extend} = D, Pkg, Cx) ->
    {Fs, Ms, Cx2} = extend(D, Pkg, Cx),
    {[{exts, Fs}, {msgs, Ms}], Cx2}.

indices(Kind, Imports) ->
    NonOption = [M || #{modifier := M} <- Imports, M =/= option],
    [I - 1 || {I, M} <- lists:zip(lists:seq(1, length(NonOption)), NonOption), M =:= Kind].

edition_atom(2023) -> 'EDITION_2023';
edition_atom(2024) -> 'EDITION_2024';
edition_atom(2026) -> 'EDITION_2026';
edition_atom(unstable) -> 'EDITION_UNSTABLE'.

%%====================================================================
%% message
%%====================================================================

message(#{name := N, body := Body} = M, Scope, Cx0) ->
    Full = join(Scope, N),
    MsgSet = message_set(Body),
    %% 字段、嵌套类型都按声明顺序；map entry 与 group 消息出现在对应字段的位置
    {Items0, Cx1} = map_acc(fun(E, C) -> member(E, Full, C) end, Body, Cx0),
    Items = lists:append(Items0),
    Fields0 = lists:append([F || {fields, F} <- Items]),
    Nested = lists:append([X || {nested, X} <- Items]),
    Enums = [E || {enum, E} <- Items],
    Exts = lists:append([X || {exts, X} <- Items]),
    Oneofs0 = [O || {oneof, O} <- Items],
    {Fields, Oneofs} = synthetic_oneofs(Fields0, Oneofs0, Cx1#cx.syntax),
    ExtRanges = lists:append([range_list(Rs, ext_range, MsgSet, Opts, Full)
                              || #{kind := extensions, ranges := Rs, options := Opts} <- Body]),
    Reserved = lists:append([[#{start => S, 'end' => msg_end(E, MsgSet)} || {S, E} <- Rs]
                             || #{kind := reserved, ranges := Rs} <- Body]),
    ResNames = lists:append([[Nm || #{name := Nm} <- Ns] || #{kind := reserved, names := Ns} <- Body]),
    Opts = [O || #{kind := option} = O <- Body],
    D = put_list(field, Fields,
        put_list(nested_type, Nested,
        put_list(enum_type, Enums,
        put_list(extension, Exts,
        put_list(oneof_decl, Oneofs,
        put_list(extension_range, ExtRanges,
        put_list(reserved_range, Reserved,
        put_list(reserved_name, ResNames,
        #{name => N})))))))),
    D1 = visibility(M, D),
    {pending(D1, 'google.protobuf.MessageOptions', Full, Opts), Cx1}.

message_set(Body) ->
    lists:any(fun(#{kind := option, name := [{simple, <<"message_set_wire_format">>}],
                    value := {ident, <<"true">>}}) -> true;
                 (_) -> false
              end, Body).

visibility(#{visibility := export}, D) -> D#{visibility => 'VISIBILITY_EXPORT'};
visibility(#{visibility := local}, D) -> D#{visibility => 'VISIBILITY_LOCAL'};
visibility(_, D) -> D.

msg_end(max, true) -> ?MAX_INT32;
msg_end(max, false) -> ?MAX_FIELD;
msg_end(E, _) -> E + 1.

range_list(Ranges, ext_range, MsgSet, Opts, Full) ->
    [pending(#{start => S, 'end' => msg_end(E, MsgSet)},
             'google.protobuf.ExtensionRangeOptions', Full, Opts)
     || {S, E} <- Ranges].

%% 返回 {fields, [F]} | {nested, [M]} | {enum, E} | {exts, [F]} | {oneof, O} | skip
member(#{kind := field} = F, Msg, Cx0) ->
    {Field, Cx1} = field(F, Msg, undefined, Cx0),
    case maps:get(type, F) of
        {map, K, V} ->
            {Entry, Cx2} = map_entry(F, K, V, Msg, Cx1),
            {[{fields, [Field]}, {nested, [Entry]}], Cx2};
        _ ->
            {[{fields, [Field]}], Cx1}
    end;
member(#{kind := group} = G, Msg, Cx0) ->
    {Field, GroupMsg, Cx1} = group(G, Msg, undefined, Cx0),
    {[{fields, [Field]}, {nested, [GroupMsg]}], Cx1};
member(#{kind := oneof, name := N, body := Body}, Msg, Cx0) ->
    %% oneof 的编号在 synthetic_oneofs/3 里统一分配；这里先标记成员所属 oneof 名
    Members = [E || #{kind := K} = E <- Body, K =:= field orelse K =:= group],
    {Items, Cx1} = map_acc(
                     fun(#{kind := field} = F, C) ->
                             {Fd, C2} = field(F, Msg, N, C), {[{fields, [Fd]}], C2};
                        (#{kind := group} = G, C) ->
                             {Fd, GM, C2} = group(G, Msg, N, C),
                             {[{fields, [Fd]}, {nested, [GM]}], C2}
                     end, Members, Cx0),
    Opts = [O || #{kind := option} = O <- Body],
    Oneof = pending(#{name => N}, 'google.protobuf.OneofOptions', join(Msg, N), Opts),
    {[{oneof, Oneof} | lists:append(Items)], Cx1};
member(#{kind := message} = M, Msg, Cx0) ->
    {D, Cx1} = message(M, Msg, Cx0),
    {[{nested, [D]}], Cx1};
member(#{kind := enum} = E, Msg, Cx0) ->
    {D, Cx1} = enum(E, Msg, Cx0),
    {[{enum, D}], Cx1};
member(#{kind := extend} = X, Msg, Cx0) ->
    {Exts, Nested, Cx1} = extend(X, Msg, Cx0),
    {[{exts, Exts}, {nested, Nested}], Cx1};
member(_, _Msg, Cx) ->
    {[], Cx}.

%%--------------------------------------------------------------------
%% 字段

%% Oneof :: undefined | 名字（先记名字，后面换成下标）
field(#{name := N, number := Num, label := Label, type := Type, options := Opts0},
      Scope, Oneof, Cx0) ->
    Full = join(Scope, N),
    {Default, JsonName, Opts} = pseudo_options(Opts0),
    TypeFields0 = field_type(Type),
    TypeFields = case Type of
                     {map, _, _} -> TypeFields0#{type_name => bpc_symbols:map_entry_name(N)};
                     _ -> TypeFields0
                 end,
    Cx1 = Cx0,
    F0 = maps:merge(#{name => N, number => Num,
                      label => label(Label, Type, Cx1#cx.syntax),
                      json_name => case JsonName of
                                       undefined -> bpc_symbols:json_name(N);
                                       J -> J
                                   end}, TypeFields),
    F1 = case {Label, Cx1#cx.syntax} of
             {optional, proto3} -> F0#{proto3_optional => true};
             _ -> F0
         end,
    F2 = case Oneof of undefined -> F1; _ -> F1#{'$oneof' => Oneof} end,
    {F3, Cx2} = default_value(Default, F2, Cx1),
    {pending(F3, 'google.protobuf.FieldOptions', Full, Opts), Cx2}.

label(_, {map, _, _}, _) -> 'LABEL_REPEATED';
label(repeated, _, _) -> 'LABEL_REPEATED';
label(required, _, _) -> 'LABEL_REQUIRED';
label(_, _, _) -> 'LABEL_OPTIONAL'.

field_type({scalar, T}) ->
    #{type => scalar_type(T)};
field_type({map, _K, _V}) ->
    %% type_name 由 field/4 补上（需要字段名）；type 与 protoc 的 parser 一样不填，
    %% 由 bpc_link 按查到的符号补（entry 名被同名枚举占了时不报 "not a message type"）
    #{};
field_type({named, Name}) ->
    %% 照原样；bpc_link 解析后补 type
    #{type_name => Name}.

scalar_type(T) ->
    list_to_atom("TYPE_" ++ string:uppercase(atom_to_list(T))).

%% 抽出伪选项 default / json_name
pseudo_options(Opts) ->
    lists:foldr(
      fun(#{name := [{simple, <<"default">>}], value := V, pos := P} = O, {_, J, Acc}) ->
              {{V, maps:get(value_pos, O, P)}, J, Acc};
         (#{name := [{simple, <<"json_name">>}], value := {string, J}}, {D, _, Acc}) ->
              {D, J, Acc};
         (O, {D, J, Acc}) ->
              {D, J, [O | Acc]}
      end, {undefined, undefined, []}, Opts).

map_entry(#{name := N}, K, V, _Msg, Cx2) ->
    EntryName = bpc_symbols:map_entry_name(N),
    KT = field_type(K),
    VT = field_type(V),
    Key = maps:merge(#{name => <<"key">>, number => 1, label => 'LABEL_OPTIONAL',
                       json_name => <<"key">>}, KT),
    Value = maps:merge(#{name => <<"value">>, number => 2, label => 'LABEL_OPTIONAL',
                         json_name => <<"value">>}, VT),
    Entry = (empty_message(EntryName))#{field => [Key, Value],
                                        options => #{map_entry => true}},
    {Entry, Cx2}.

group(#{name := N, number := Num, label := Label, options := Opts0, body := Body,
        name_pos := Pos}, Scope, Oneof, Cx1) ->
    FieldName = string:lowercase(N),
    {Default, JsonName, Opts} = pseudo_options(Opts0),
    %% type_name 照 protoc 解析器写成组名本身，由 bpc_link 解析
    F0 = #{name => FieldName, number => Num, label => label(Label, group, Cx1#cx.syntax),
           type => 'TYPE_GROUP', type_name => N,
           json_name => case JsonName of undefined -> bpc_symbols:json_name(FieldName); J -> J end},
    F01 = case Default of
              undefined -> F0;
              {DV, _} -> F0#{'$default' => DV}       % bpc_build 报 "Messages can't have default values."
          end,
    F1 = case Oneof of undefined -> F01; _ -> F01#{'$oneof' => Oneof} end,
    {GroupMsg, Cx2} = message(#{name => N, body => Body, visibility => default, name_pos => Pos},
                              Scope, Cx1),
    {pending(F1, 'google.protobuf.FieldOptions', join(Scope, FieldName), Opts), GroupMsg, Cx2}.

%% oneof：成员先带 '$oneof' => Name；这里换成 oneof_index，再为 proto3 optional 追加合成 oneof。
synthetic_oneofs(Fields0, Oneofs0, Syntax) ->
    Index = maps:from_list(lists:zip([maps:get(name, O) || O <- Oneofs0],
                                     lists:seq(0, length(Oneofs0) - 1))),
    Fields1 = [case maps:take('$oneof', F) of
                   {O, F2} -> F2#{oneof_index => maps:get(O, Index)};
                   error -> F
               end || F <- Fields0],
    case Syntax of
        proto3 ->
            Taken0 = sets:from_list([maps:get(name, F) || F <- Fields1]
                                    ++ [maps:get(name, O) || O <- Oneofs0], [{version, 2}]),
            {Fields2, Extra, _, _} =
                lists:foldl(
                  fun(#{proto3_optional := true, name := N} = F, {Acc, Os, Next, Taken}) ->
                          OName = synthetic_name(N, Taken),
                          {[F#{oneof_index => Next} | Acc], [#{name => OName} | Os], Next + 1,
                           sets:add_element(OName, Taken)};
                     (F, {Acc, Os, Next, Taken}) ->
                          {[F | Acc], Os, Next, Taken}
                  end, {[], [], length(Oneofs0), Taken0}, Fields1),
            {lists:reverse(Fields2), Oneofs0 ++ lists:reverse(Extra)};
        _ ->
            {Fields1, Oneofs0}
    end.

synthetic_name(N, Taken) ->
    Base = case N of <<$_, _/binary>> -> N; _ -> <<$_, N/binary>> end,
    prefix_x(Base, Taken).

prefix_x(Name, Taken) ->
    case sets:is_element(Name, Taken) of
        true -> prefix_x(<<$X, Name/binary>>, Taken);
        false -> Name
    end.

%%--------------------------------------------------------------------
%% default_value：照 protoc 的 FieldDescriptor::CopyTo 输出格式

default_value(undefined, F, Cx) ->
    {F, Cx};
default_value({Value, Pos}, #{type := Type} = F, Cx) ->
    case format_default(Type, Value, F) of
        {ok, Text} -> {F#{default_value => Text}, Cx};
        {error, Msg} -> {F, add_err(Cx, Pos, Msg)}
    end;
default_value({Value, _Pos}, F, Cx) ->
    %% 具名类型：等 bpc_link 解析出是枚举还是消息再处理
    {F#{'$default' => Value}, Cx}.

format_default(T, V, _F) when T =:= 'TYPE_INT32'; T =:= 'TYPE_SINT32'; T =:= 'TYPE_SFIXED32' ->
    int_default(V, -(1 bsl 31), (1 bsl 31) - 1);
format_default(T, V, _F) when T =:= 'TYPE_INT64'; T =:= 'TYPE_SINT64'; T =:= 'TYPE_SFIXED64' ->
    int_default(V, -(1 bsl 63), (1 bsl 63) - 1);
format_default(T, V, _F) when T =:= 'TYPE_UINT32'; T =:= 'TYPE_FIXED32' ->
    uint_default(V, (1 bsl 32) - 1);
format_default(T, V, _F) when T =:= 'TYPE_UINT64'; T =:= 'TYPE_FIXED64' ->
    uint_default(V, (1 bsl 64) - 1);
format_default('TYPE_DOUBLE', V, _F) ->
    case number(V) of
        {ok, X} -> {ok, format_double(X)};
        error -> {error, "Expected number."}
    end;
format_default('TYPE_FLOAT', V, _F) ->
    case number(V) of
        {ok, X} -> {ok, format_float(to_float32(X))};
        error -> {error, "Expected number."}
    end;
format_default('TYPE_BOOL', {ident, B}, _F) when B =:= <<"true">>; B =:= <<"false">> ->
    {ok, B};
format_default('TYPE_BOOL', _, _F) ->
    {error, "Expected \"true\" or \"false\"."};
format_default('TYPE_STRING', {string, S}, _F) ->
    {ok, S};
format_default('TYPE_STRING', _, _F) ->
    {error, "Expected string for field default value."};
format_default('TYPE_BYTES', {string, S}, _F) ->
    {ok, c_escape(S)};
format_default('TYPE_BYTES', _, _F) ->
    {error, "Expected string."};
format_default('TYPE_ENUM', {ident, Id}, _F) ->
    %% 值是否存在由 bpc_validate 检查（需要枚举定义）
    {ok, Id};
format_default('TYPE_ENUM', _, _F) ->
    {error, "Default value for an enum field must be an identifier."};
format_default(T, _, _F) when T =:= 'TYPE_MESSAGE'; T =:= 'TYPE_GROUP' ->
    {error, "Messages can't have default values."}.

int_default({int, I}, Min, Max) when I >= Min, I =< Max -> {ok, integer_to_binary(I)};
int_default({int, _}, _, _) -> {error, "Integer out of range."};
int_default(_, _, _) -> {error, "Expected integer for field default value."}.

uint_default({int, I}, _Max) when I < 0 -> {error, "Unsigned field can't have negative default value."};
uint_default({int, I}, Max) when I =< Max -> {ok, integer_to_binary(I)};
uint_default({int, _}, _) -> {error, "Integer out of range."};
uint_default(_, _) -> {error, "Expected integer for field default value."}.

number({int, I}) -> {ok, float_or_inf(I)};
number({float, F}) -> {ok, F};
number({ident, <<"inf">>}) -> {ok, infinity};
number({ident, <<"nan">>}) -> {ok, nan};
number({neg_ident, <<"inf">>}) -> {ok, '-infinity'};
number({neg_ident, <<"nan">>}) -> {ok, nan};
number(_) -> error.

float_or_inf(I) ->
    try float(I) catch error:badarg when I > 0 -> infinity; error:badarg -> '-infinity' end.

to_float32(X) when is_float(X) ->
    try <<F:32/float>> = <<X:32/float>>, F
    catch error:_ when X > 0 -> infinity;
          error:_ -> '-infinity'
    end;
to_float32(X) -> X.

-doc "protoc SimpleDtoa：先 15 位有效数字，不能往返就用 17 位。".
-spec format_double(float() | infinity | '-infinity' | nan) -> binary().
format_double(infinity) -> <<"inf">>;
format_double('-infinity') -> <<"-inf">>;
format_double(nan) -> <<"nan">>;
format_double(X) ->
    S15 = format_g(X, 15),
    case binary_to_float_safe(S15) =:= X of
        true -> S15;
        false -> format_g(X, 17)
    end.

-doc "protoc SimpleFtoa：先 6 位有效数字，按 float 不能往返就用 9 位。".
-spec format_float(float() | infinity | '-infinity' | nan) -> binary().
format_float(infinity) -> <<"inf">>;
format_float('-infinity') -> <<"-inf">>;
format_float(nan) -> <<"nan">>;
format_float(X) ->
    S6 = format_g(X, 6),
    case to_float32(binary_to_float_safe(S6)) =:= X of
        true -> S6;
        false -> format_g(X, 9)
    end.

%% C 的 "%.Pg"
format_g(X, _P) when X == 0 ->
    case <<X/float>> of
        <<1:1, _:63>> -> <<"-0">>;
        _ -> <<"0">>
    end;
format_g(X, P) ->
    Sci = float_to_list(X, [{scientific, P - 1}]),
    [Mant, ExpS] = string:split(Sci, "e"),
    Exp = list_to_integer(ExpS),
    if
        Exp < -4; Exp >= P ->
            Sign = case Exp < 0 of true -> "-"; false -> "+" end,
            AbsE = integer_to_list(abs(Exp)),
            E2 = case length(AbsE) of 1 -> "0" ++ AbsE; _ -> AbsE end,
            list_to_binary([strip_zeros(Mant), "e", Sign, E2]);
        true ->
            %% 不用 {decimals, N}：它的舍入与 C 的 %g 不一致；用科学计数法的有效数字自己摆小数点
            {Sign, Digits} = case Mant of
                                 [$- | M] -> {"-", [C || C <- M, C =/= $.]};
                                 M -> {"", [C || C <- M, C =/= $.]}
                             end,
            Fixed = case Exp >= 0 of
                        true ->
                            {Int, Frac} = lists:split(Exp + 1, Digits),
                            Int ++ "." ++ Frac;
                        false ->
                            "0." ++ lists:duplicate(-Exp - 1, $0) ++ Digits
                    end,
            list_to_binary(Sign ++ strip_zeros(Fixed))
    end.

strip_zeros(S) ->
    case lists:member($., S) of
        true -> string:trim(string:trim(S, trailing, "0"), trailing, ".");
        false -> S
    end.

binary_to_float_safe(B) ->
    S = binary_to_list(B),
    S2 = case lists:member($., S) of
             true -> S;
             false ->
                 case string:split(S, "e") of
                     [M, E] -> M ++ ".0e" ++ E;
                     [M] -> M ++ ".0"
                 end
         end,
    list_to_float(S2).

-doc "protoc CEscape：`\\n \\r \\t \\\" \\' \\\\` 用转义，其余不可打印字节用三位八进制。".
-spec c_escape(binary()) -> binary().
c_escape(Bin) ->
    << <<(esc(C))/binary>> || <<C>> <= Bin >>.

esc($\n) -> <<"\\n">>;
esc($\r) -> <<"\\r">>;
esc($\t) -> <<"\\t">>;
esc($") -> <<"\\\"">>;
esc($') -> <<"\\'">>;
esc($\\) -> <<"\\\\">>;
esc(C) when C < 32; C >= 127 ->
    list_to_binary(io_lib:format("\\~3.8.0B", [C]));
esc(C) -> <<C>>.

%%====================================================================
%% enum / service / extend
%%====================================================================

enum(#{name := N, body := Body} = E, Scope, Cx) ->
    Full = join(Scope, N),
    Values = [pending(#{name => V, number => Num}, 'google.protobuf.EnumValueOptions',
                      join(Scope, V), Opts)
              || #{kind := enum_value, name := V, number := Num, options := Opts} <- Body],
    Reserved = lists:append([[#{start => S, 'end' => enum_end(En)} || {S, En} <- Rs]
                             || #{kind := reserved, ranges := Rs} <- Body]),
    ResNames = lists:append([[Nm || #{name := Nm} <- Ns] || #{kind := reserved, names := Ns} <- Body]),
    Opts = [O || #{kind := option} = O <- Body],
    D = put_list(value, Values,
        put_list(reserved_range, Reserved,
        put_list(reserved_name, ResNames, #{name => N}))),
    {pending(visibility(E, D), 'google.protobuf.EnumOptions', Full, Opts), Cx}.

enum_end(max) -> ?MAX_INT32;
enum_end(E) -> E.

service(#{name := N, body := Body}, Scope, Cx0) ->
    Full = join(Scope, N),
    {Methods, Cx1} = map_acc(fun(R, C) -> method(R, Full, C) end,
                             [R || #{kind := rpc} = R <- Body], Cx0),
    Opts = [O || #{kind := option} = O <- Body],
    D = put_list(method, Methods, #{name => N}),
    {pending(D, 'google.protobuf.ServiceOptions', Full, Opts), Cx1}.

method(#{name := N, input := #{type := InT} = In, output := #{type := OutT} = Out,
         options := Opts} = R, Svc, Cx2) ->
    Full = join(Svc, N),
    M0 = #{name => N, input_type => InT, output_type => OutT},
    M1 = case In of #{stream := true} -> M0#{client_streaming => true}; _ -> M0 end,
    M2 = case Out of #{stream := true} -> M1#{server_streaming => true}; _ -> M1 end,
    M3 = case {Opts, maps:get(body, R, false)} of
             %% 带 { } 块的方法：protoc 总会输出 MethodOptions（哪怕是空的）
             {[], true} -> M2#{options => {pending_empty, 'google.protobuf.MethodOptions'}};
             _ -> pending(M2, 'google.protobuf.MethodOptions', Full, Opts)
         end,
    {M3, Cx2}.

extend(#{extendee := ExtName, body := Body}, Scope, Cx1) ->
    {Items, Cx2} = map_acc(
                     fun(#{kind := field} = F, Cf) ->
                             {Fd, C2} = field(F, Scope, undefined, Cf),
                             {{Fd#{extendee => ExtName}, []}, C2};
                        (#{kind := group} = G, Cg) ->
                             {Fd, GM, C2} = group(G, Scope, undefined, Cg),
                             {{Fd#{extendee => ExtName}, [GM]}, C2}
                     end, Body, Cx1),
    {[F || {F, _} <- Items], lists:append([M || {_, M} <- Items]), Cx2}.

%%====================================================================
%% 工具
%%====================================================================

pending(D, OptMsg, Scope, Opts) ->
    D#{options => {pending, OptMsg, Scope, Opts}}.

%% repeated 字段总是出现（空列表也写），与 gpb 解码结果一致
put_list(K, L, M) -> M#{K => L}.

%% 一个空消息描述的全部 repeated 字段
empty_message(Name) ->
    maps:from_list([{name, Name} | [{K, []} || K <- [field, nested_type, enum_type, extension,
                                                     oneof_decl, extension_range,
                                                     reserved_range, reserved_name]]]).

map_acc(F, L, Cx) ->
    {Rev, Cx2} = lists:foldl(fun(X, {Acc, C}) -> {Y, C2} = F(X, C), {[Y | Acc], C2} end,
                             {[], Cx}, L),
    {lists:reverse(Rev), Cx2}.

join(<<>>, N) -> N;
join(S, N) -> <<S/binary, $., N/binary>>.

add_err(Cx, Pos, Msg) ->
    Cx#cx{diags = [bpc_diag:error(Cx#cx.file, Pos, Msg) | Cx#cx.diags]}.
