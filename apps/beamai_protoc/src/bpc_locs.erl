-module(bpc_locs).
-moduledoc """
源码位置表：中端的错误要报在 protoc 报的那个 token 上，而 IR 要与 protoc 的
descriptor 完全一致、不能夹带位置，所以位置单独放一张表。

键是 `{Element, Kind}`：Element 是元素的全名（与 IR / 符号表一致；group 的字段名是
小写名），文件本身用 `file`；Kind 对应 protoc 的 `ErrorCollector::ErrorLocation`。

只记 protoc 的解析器记录的那些位置（`RecordLegacyLocation`）：没记录的取出来是 `none`，
诊断就不带行列（protoc 也是这样）。oneof、合成的 map entry 没有任何位置；`extendee`
只记在 `extend` 块的第一个字段上；文件的 `name` 是 `package` 语句。

| Kind | token |
|---|---|
| `name` | 元素名 |
| `number` | 字段号 / 枚举值 |
| `type` | 字段类型（map 字段是 `map` 关键字，group 是 `group` 关键字） |
| `default_value` | `default = ` 后面的值 |
| `json_name` | `json_name` 选项名 |
| `extendee` | `extend` 后面的类型名 |
| `input_type` / `output_type` | rpc 的参数 / 返回类型名 |
| `editions` | `syntax` / `edition` 语句 |
| `other` | 文件开头（只有文件有） |

元素名另外按种类记一份 `{Element, {name, Kind}}`（Kind 为 message / enum / enum_value /
field / service / method）：重名时同一个全名对应几个元素，protoc 的位置表按元素区分，
登记符号时要取到各自的位置。

范围另有键 `{{range, Owner, extensions | reserved, Index}, number}`（Index 从 0 起，
按源码里出现的顺序），import 是 `{{import, Path}, import}`。
""".

-export([collect/1, get/3]).

-export_type([locs/0]).

-type locs() :: #{term() => bpc_diag:pos()}.

-doc "从 AST 收集位置表。".
-spec collect(bpc_parse:ast()) -> locs().
collect(Ast) ->
    Pkg = case maps:get(package, Ast) of undefined -> <<>>; #{name := P} -> P end,
    L0a = #{{file, other} => {1, 1}},
    L0 = case maps:get(package, Ast) of
             #{pos := PkgPos} -> L0a#{{file, name} => PkgPos};
             _ -> L0a
         end,
    L1 = case maps:get(syntax_pos, Ast, undefined) of
             undefined -> L0;
             SP -> L0#{{file, editions} => SP}
         end,
    L2 = lists:foldl(fun(#{path := P, pos := Pos}, A) -> A#{{{import, P}, import} => Pos} end,
                     L1, maps:get(imports, Ast)),
    lists:foldl(fun(D, A) -> def(D, Pkg, A) end, L2, maps:get(defs, Ast)).

-doc "取位置；protoc 没有记录的返回 `none`。".
-spec get(term(), atom() | {name, atom()}, locs()) -> bpc_diag:pos().
get(Element, Kind, Locs) ->
    maps:get({Element, Kind}, Locs, none).

def(#{kind := message, name := N, name_pos := NP, body := Body}, Scope, L0) ->
    Full = join(Scope, N),
    L1 = L0#{{Full, name} => NP, {Full, {name, message}} => NP},
    {L2, _, _} = lists:foldl(fun(E, {A, Ext, Res}) -> member(E, Full, A, Ext, Res) end,
                             {L1, 0, 0}, Body),
    L2;
def(#{kind := enum, name := N, name_pos := NP, body := Body}, Scope, L0) ->
    Full = join(Scope, N),
    L1 = L0#{{Full, name} => NP, {Full, {name, enum}} => NP},
    {L2, _} = lists:foldl(
                fun(#{kind := enum_value, name := V} = EV, {A, R}) ->
                        VF = join(Scope, V),
                        {A#{{VF, name} => maps:get(name_pos, EV),
                            {VF, {name, enum_value}} => maps:get(name_pos, EV),
                            {VF, number} => maps:get(number_pos, EV, maps:get(name_pos, EV))}, R};
                   (#{kind := reserved, ranges := Rs} = RN, {A, R}) ->
                        {ranges(Full, reserved, Rs, RN, R, A), R + length(Rs)};
                   (_, Acc) -> Acc
                end, {L1, 0}, Body),
    L2;
def(#{kind := service, name := N, name_pos := NP, body := Body}, Scope, L0) ->
    Full = join(Scope, N),
    lists:foldl(fun(#{kind := rpc, name := M, name_pos := MP, input := In, output := Out}, A) ->
                        MF = join(Full, M),
                        A#{{MF, name} => MP, {MF, {name, method}} => MP,
                           {MF, input_type} => maps:get(pos, In, MP),
                           {MF, output_type} => maps:get(pos, Out, MP)};
                   (_, A) -> A
                end, L0#{{Full, name} => NP, {Full, {name, service}} => NP}, Body);
def(#{kind := extend, body := Body} = X, Scope, L0) ->
    EP = maps:get(extendee_pos, X, maps:get(pos, X)),
    {L, _} = lists:foldl(
               fun(F, {A, First}) ->
                       {A2, FName} = field(F, Scope, A),
                       %% protoc 只给 extend 块的第一个字段记 EXTENDEE
                       A3 = case First of
                                true -> A2#{{FName, extendee} => EP};
                                false -> A2
                            end,
                       A4 = case F of
                                #{kind := group} -> def(group_msg(F), Scope, A3);
                                _ -> A3
                            end,
                       {A4, false}
               end, {L0, true}, Body),
    L.

member(#{kind := K} = F, Msg, L, Ext, Res) when K =:= field ->
    {L2, _} = field(F, Msg, L),
    {L2, Ext, Res};
member(#{kind := group} = G, Msg, L, Ext, Res) ->
    {L2, _} = field(G, Msg, L),
    {def(group_msg(G), Msg, L2), Ext, Res};
member(#{kind := oneof, body := Body}, Msg, L1, Ext, Res) ->
    %% protoc 不记 oneof 的位置
    lists:foldl(fun(E, {A, X, R}) -> member(E, Msg, A, X, R) end, {L1, Ext, Res},
                [E || #{kind := K} = E <- Body, K =:= field orelse K =:= group]);
member(#{kind := extensions, ranges := Rs} = E, Msg, L, Ext, Res) ->
    {ranges(Msg, extensions, Rs, E, Ext, L), Ext + length(Rs), Res};
member(#{kind := reserved, ranges := Rs} = E, Msg, L, Ext, Res) ->
    {ranges(Msg, reserved, Rs, E, Res, L), Ext, Res + length(Rs)};
member(#{kind := K} = D, Msg, L, Ext, Res) when K =:= message; K =:= enum; K =:= extend ->
    {def(D, Msg, L), Ext, Res};
member(_, _Msg, L, Ext, Res) ->
    {L, Ext, Res}.

field(#{name := N0, name_pos := NP} = F, Scope, L) ->
    N = case F of
            #{kind := group} -> string:lowercase(N0);
            _ -> N0
        end,
    Full = join(Scope, N),
    L1 = L#{{Full, name} => NP, {Full, {name, field}} => NP,
            {Full, number} => maps:get(number_pos, F, NP),
            {Full, type} => maps:get(type_pos, F, maps:get(pos, F))},
    L2 = lists:foldl(fun(#{name := [{simple, <<"default">>}]} = O, A) ->
                             A#{{Full, default_value} => maps:get(value_pos, O, maps:get(pos, O))};
                        (#{name := [{simple, <<"json_name">>}]} = O, A) ->
                             A#{{Full, json_name} => maps:get(name_pos, O, maps:get(pos, O))};
                        (_, A) -> A
                     end, L1, maps:get(options, F, [])),
    {L2, Full}.

group_msg(#{name := N, name_pos := NP, body := Body}) ->
    #{kind => message, name => N, name_pos => NP, body => Body}.

ranges(Owner, Kind, Rs, Node, Start, L) ->
    Poss = maps:get(range_pos, Node, [maps:get(pos, Node) || _ <- Rs]),
    {L2, _} = lists:foldl(fun(P, {A, I}) -> {A#{{{range, Owner, Kind, I}, number} => P}, I + 1} end,
                          {L, Start}, Poss),
    L2.

join(<<>>, N) -> N;
join(S, N) -> <<S/binary, $., N/binary>>.
