-module(bpc_gen_records).
-moduledoc """
`msg_format => records | native_records` 的 map ↔ record 边界转换。

内部 `'$encode' / '$decode' / '$merge' / '$verify'` 与 JSON 运行时继续使用 map；
公共 API 在入口 / 出口调用这里生成的 `'$to_map'/2` 和 `'$from_map'/2`。因此内部
递归、跨模块组合、扩展与未知字段都不需要复制一份 record 逻辑。非自举外部消息假定
使用相同的 `msg_format`；自举的 WKT 模块继续使用 map。
""".

-export([definitions/1, header/1, functions/1]).

-import(bpc_gen_erl, [q/1, s/1, fmt/2, join/2]).
%% oneof 字段在 record pattern 里需要一个和字段名无关的变量名。
-import(bpc_gen_erl, [var/2]).
-import(bpc_gen_encode, [zero/2]).

-spec definitions(bpc_gen_erl:model()) -> iodata().
definitions(#{messages := Msgs} = M) ->
    Real = [Msg || #{map_entry := false, synthetic := false} = Msg <- Msgs],
    case maps:get(msg_format, M, maps) of
        maps -> [];
        records -> [record_definition(Msg) || Msg <- Real];
        native_records ->
            Export = case Real of
                         [] -> [];
                         _ -> ["-export_record([", join(", ", [q(N) || #{name := N} <- Real]), "]).\n"]
                     end,
            [Export,
             [fmt("-record #~ts{~ts}.\n", [q(Name), join(", ", fields(Msg))])
              || #{name := Name} = Msg <- Real]]
    end.

-spec header(bpc_gen_erl:model()) -> iodata().
header(#{module := Mod, messages := Msgs} = M) ->
    Real = [Msg || #{map_entry := false, synthetic := false} = Msg <- Msgs],
    case maps:get(msg_format, M, maps) of
        maps -> [];
        records -> definitions(M);
        native_records ->
            case Real of
                [] -> [];
                _ -> ["-import_record(", q(Mod), ", [", join(", ", [q(N) || #{name := N} <- Real]),
                      "]).\n"]
            end
    end.

record_definition(#{name := Name} = Msg) ->
    fmt("-record(~ts, {~ts}).\n", [q(Name), join(", ", fields(Msg))]).

fields(#{fields := Fs, oneofs := Oneofs, ext_ranges := Ranges} = Msg) ->
    [field_default(F, Msg) || #{oneof := none} = F <- Fs]
        ++ case maps:get(oneof_mode, Msg, tagged) of
               tagged -> [oneof_default(O) || {O, _} <- Oneofs];
               flat -> [field_default(F, Msg) || {_, OFs} <- Oneofs, F <- OFs]
           end
        ++ ["'$unknown' = <<>>"]
        ++ case Ranges of
               [] -> [];
               _ -> ["'$extensions' = #{}"]
           end.

field_default(#{name := N, repeated := true}, _Msg) -> [q(N), " = []"];
field_default(#{name := N, kind := map}, _Msg) -> [q(N), " = #{}"];
field_default(#{name := N, presence := implicit} = F, Msg) -> [q(N), " = ", zero(F, Msg)];
field_default(#{name := N}, _Msg) -> [q(N), " = undefined"].

oneof_default(O) -> [q(O), " = undefined"].

-spec functions(bpc_gen_erl:model()) -> iodata().
functions(#{messages := Msgs} = M) ->
    Real = [Msg || #{map_entry := false, synthetic := false} = Msg <- Msgs],
    ["-doc false.\n-spec '$to_map'(term(), atom()) -> map().\n",
     [to_map(Msg, M) || Msg <- Real],
     "'$to_map'(Msg, Name) -> erlang:error({protobuf_record, {bad_message, Name, Msg}}).\n",
     "-doc false.\n-spec '$from_map'(term(), atom()) -> term().\n",
     [from_map(Msg, M) || Msg <- Real],
     "'$from_map'(Msg, Name) -> erlang:error({protobuf_record, {bad_message, Name, Msg}}).\n",
     "-doc false.\n-spec '$compact'(list()) -> list().\n",
     "'$compact'(Pairs) -> [{K, V} || {K, V} <- Pairs, V =/= undefined].\n"].

%%--------------------------------------------------------------------

to_map(#{name := Name} = Msg, _M) ->
    [fmt("'$to_map'(Msg, ~ts) when element(1, Msg) =:= ~ts ->\n", [q(Name), q(Name)]),
     "    maps:from_list('$compact'(", to_pairs(Msg), "));\n",
     fmt("'$to_map'(Msg, ~ts) when is_map(Msg) -> Msg;\n", [q(Name)])].

to_pairs(#{fields := Fs, oneofs := Oneofs, ext_ranges := Ranges} = Msg) ->
    Pattern = record_pattern(Msg),
    Parts = [pair(F, Msg) || #{oneof := none} = F <- Fs]
        ++ case maps:get(oneof_mode, Msg, tagged) of
               tagged -> [oneof_pair(O, I, OFs, Msg) || {{O, OFs}, I} <- indexed(Oneofs)];
               flat -> [pair(F, Msg) || {_, OFs} <- Oneofs, F <- OFs]
           end
        ++ ["case U of <<>> -> []; _ -> [{'$unknown', U}] end"]
        ++ case Ranges of
               [] -> [];
               _ -> ["case E of #{} -> []; _ -> [{'$extensions', E}] end"]
           end,
    [fmt("case Msg of ~ts -> [", [Pattern]), join(", ", Parts), "] end"].

record_pattern(#{name := Name, fields := Fs, oneofs := Oneofs, ext_ranges := Ranges} = Msg) ->
    Plain = [[q(FN), " = ", var(F)] || #{name := FN} = F <- Fs, maps:get(oneof, F) =:= none],
    OneofPs = case maps:get(oneof_mode, Msg, tagged) of
                  tagged -> [[q(O), " = ", var("O", I)] || {{O, _}, I} <- indexed(Oneofs)];
                  flat -> [[q(FN), " = ", var(F)] || {_, OFs} <- Oneofs, #{name := FN} = F <- OFs]
              end,
    Extras = ["'$unknown' = U"]
        ++ case Ranges of [] -> []; _ -> ["'$extensions' = E"] end,
    fmt("#~ts{~ts}", [q(Name), join(", ", Plain ++ OneofPs ++ Extras)]).

var(#{number := N}) -> ["V", s(N)].

indexed(List) -> lists:zip(List, lists:seq(1, length(List))).

pair(#{name := Name} = F, M) ->
    ["{", q(Name), ", ", to_value(F, var(F), M), "}"].

oneof_pair(O, I, OFs, M) ->
    V = var("O", I),
    Clauses = [["{", q(FN), ", X} -> {", q(O), ", {", q(FN), ", ",
               to_value(F, "X", M), "}}"]
               || #{name := FN} = F <- OFs],
    ["case ", V, " of undefined -> []; ", join("; ", Clauses),
     "; Other -> {", q(O), ", Other} end"].

to_value(#{kind := map, value := Value}, Expr, M) ->
    ["#{MK => ", to_value(Value, "MV", M), " || MK := MV <- ", Expr, "}"];
to_value(#{repeated := true} = F, V, M) ->
    ["[", to_value(F#{repeated := false}, "X", M), " || X <- ", V, "]"];
to_value(#{kind := K, msg := {local, N}} = F, V, _M) when K =:= message; K =:= group ->
    singular(F, V, fmt("'$to_map'(~ts, ~ts)", [V, q(N)]));
to_value(#{kind := K, msg := {Mod, N}} = F, V, _M) when K =:= message; K =:= group ->
    Call = case maps_msg_module(Mod) of
               true -> V;
               false -> fmt("~ts:'$to_map'(~ts, ~ts)", [q(Mod), V, q(N)])
           end,
    singular(F, V, Call);
to_value(_F, V, _M) -> V.

singular(#{repeated := true}, _V, Expr) -> Expr;
singular(#{kind := map}, _V, Expr) -> Expr;
singular(_F, V, Expr) -> ["case ", V, " of undefined -> undefined; X -> ", Expr, " end"].

%%--------------------------------------------------------------------

from_map(#{name := Name} = Msg, _M) ->
    [fmt("'$from_map'(Map, ~ts) when element(1, Map) =:= ~ts -> Map;\n", [q(Name), q(Name)]),
     fmt("'$from_map'(Map, ~ts) when is_map(Map) -> ", [q(Name)]),
     record(Msg), ";\n"].

record(#{name := Name, fields := Fs, oneofs := Oneofs, ext_ranges := Ranges} = Msg) ->
    Plain = [[q(FN), " = ", from_value(F, Msg)] || #{name := FN, oneof := none} = F <- Fs],
    Oneofs1 = case maps:get(oneof_mode, Msg, tagged) of
                  tagged -> [tagged_oneof(O, OFs, Msg) || {O, OFs} <- Oneofs];
                  flat -> [[q(FN), " = ", from_value(F, Msg)]
                           || {_, OFs} <- Oneofs, #{name := FN} = F <- OFs]
              end,
    Extra = ["'$unknown' = maps:get('$unknown', Map, <<>>)"]
        ++ case Ranges of [] -> []; _ -> ["'$extensions' = maps:get('$extensions', Map, #{})"] end,
    fmt("#~ts{~ts}", [q(Name), join(", ", Plain ++ Oneofs1 ++ Extra)]).

from_value(#{name := N, kind := map, value := V}, M) ->
    ["#{MK => ", from_item(V, "MV", M), " || MK := MV <- maps:get(", q(N), ", Map, #{})}"];
from_value(#{name := N, repeated := true} = F, M) ->
    ["[", from_item(F, "X", M), " || X <- maps:get(", q(N), ", Map, [])]"];
from_value(#{name := N, kind := K, msg := {local, FN}}, _M)
    when K =:= message; K =:= group ->
    ["case maps:get(", q(N), ", Map, undefined) of undefined -> undefined; X -> '$from_map'(X, ",
     q(FN), ") end"];
from_value(#{name := N, kind := K, msg := {Mod, FN}}, _M)
    when K =:= message; K =:= group ->
    Call = case maps_msg_module(Mod) of
               true -> "X";
               false -> fmt("~ts:'$from_map'(X, ~ts)", [q(Mod), q(FN)])
           end,
    ["case maps:get(", q(N), ", Map, undefined) of undefined -> undefined; X -> ", Call, " end"];
from_value(#{name := N} = F, M) ->
    ["maps:get(", q(N), ", Map, ", default(F, M), ")"].

tagged_oneof(O, OFs, M) ->
    Clauses = [["{", q(FN), ", X} -> {", q(FN), ", ", from_item(F, "X", M), "}"]
               || #{name := FN} = F <- OFs],
    [q(O), " = case maps:get(", q(O), ", Map, undefined) of undefined -> undefined; ",
     join("; ", Clauses), "; Other -> Other end"].

from_item(#{kind := K, msg := {local, N}}, V, _M) when K =:= message; K =:= group ->
    fmt("'$from_map'(~ts, ~ts)", [V, q(N)]);
from_item(#{kind := K, msg := {Mod, N}}, V, _M) when K =:= message; K =:= group ->
    case maps_msg_module(Mod) of
        true -> V;
        false -> fmt("~ts:'$from_map'(~ts, ~ts)", [q(Mod), V, q(N)])
    end;
from_item(_F, V, _M) -> V.

default(#{presence := implicit} = F, M) -> zero(F, M);
default(_F, _M) -> "undefined".

%% 自举模块没有 '$to_map' / '$from_map'；它们本来就是 map 表示，直接透传。
maps_msg_module(Mod) -> lists:member(Mod, bpc_gen_erl:bootstrapped_modules()).
