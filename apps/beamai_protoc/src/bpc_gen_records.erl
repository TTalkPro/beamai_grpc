-module(bpc_gen_records).
-moduledoc """
`msg_format => records | native_records` 的 map ↔ record 边界转换。

内部 `'$encode' / '$decode' / '$merge' / '$verify'` 与 JSON 运行时继续使用 map；
公共 API 在入口 / 出口调用这里生成的 `'$to_map'/2` 和 `'$from_map'/2`。因此内部
递归、跨模块组合、扩展与未知字段都不需要复制一份 record 逻辑。非自举外部消息假定
使用相同的 `msg_format`；自举的 WKT 模块继续使用 map。

`'$to_map'/2` 是宽松的：认得的 record 转成 map，map 原样透传，别的值（类型不对的字段、
别的 record）也原样留下，交给 map 版的 `'$encode'` / `'$verify'` 报错（带字段路径）。
record 的匹配只用 `#Name{...}` 模式，不用 `element/2`，tuple record 与 native record 都适用。

`native_records` 是实验功能：输出在 OTP 28 上编译不了（解析器不认识 `-record #Name{}`），
也还没有在实现了 EEP 79 的 OTP 上验证过。
""".

-export([definitions/1, header/1, functions/1]).

-import(bpc_gen_erl, [q/1, s/1, fmt/2, join/2]).
%% oneof 字段在 record pattern 里需要一个和字段名无关的变量名。
-import(bpc_gen_erl, [var/2]).
-import(bpc_gen_encode, [zero/2]).

-spec definitions(bpc_gen_erl:model()) -> iodata().
definitions(M) ->
    Real = real(M),
    case maps:get(msg_format, M, maps) of
        maps -> [];
        records -> [record_definition(Msg, M) || Msg <- Real];
        native_records ->
            Export = case Real of
                         [] -> [];
                         _ -> ["-export_record([", join(", ", [q(N) || #{name := N} <- Real]), "]).\n"]
                     end,
            [Export,
             [fmt("-record #~ts{~ts}.\n", [q(Name), join(", ", fields(Msg, M))])
              || #{name := Name} = Msg <- Real]]
    end.

-spec header(bpc_gen_erl:model()) -> iodata().
header(#{module := Mod} = M) ->
    Real = real(M),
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

real(#{messages := Msgs}) ->
    [Msg || #{map_entry := false, synthetic := false} = Msg <- Msgs].

record_definition(#{name := Name} = Msg, M) ->
    fmt("-record(~ts, {~ts}).\n", [q(Name), join(", ", fields(Msg, M))]).

fields(#{fields := Fs, oneofs := Oneofs, ext_ranges := Ranges}, M) ->
    [field_default(F, M) || #{oneof := none} = F <- Fs]
        ++ case maps:get(oneof_mode, M, tagged) of
               tagged -> [oneof_default(O) || {O, _} <- Oneofs];
               flat -> [field_default(F, M) || {_, OFs} <- Oneofs, F <- OFs]
           end
        ++ ["'$unknown' = <<>>"]
        ++ case Ranges of
               [] -> [];
               _ -> ["'$extensions' = #{}"]
           end.

%% map 字段在 IR 里也是 repeated，先认 map
field_default(#{name := N, kind := map}, _M) -> [q(N), " = #{}"];
field_default(#{name := N, repeated := true}, _M) -> [q(N), " = []"];
field_default(#{name := N, presence := implicit} = F, M) -> [q(N), " = ", zero(F, M)];
field_default(#{name := N}, _M) -> [q(N), " = undefined"].

oneof_default(O) -> [q(O), " = undefined"].

-spec functions(bpc_gen_erl:model()) -> iodata().
functions(M) ->
    Real = real(M),
    ["-doc false.\n-spec '$to_map'(term(), atom()) -> term().\n",
     [to_map(Msg, M) || Msg <- Real],
     "'$to_map'(Msg, _Name) -> Msg.\n",
     "-doc false.\n-spec '$from_map'(term(), atom()) -> term().\n",
     [from_map(Msg, M) || Msg <- Real],
     "'$from_map'(Msg, Name) -> erlang:error({protobuf_record, {bad_message, Name, Msg}}).\n",
     case Real of
         [] -> [];
         _ -> ["-doc false.\n-spec '$compact'(list()) -> map().\n",
               "'$compact'(Pairs) -> maps:from_list([{K, V} || {K, V} <- Pairs, V =/= undefined]).\n"]
     end].

%%--------------------------------------------------------------------
%% record → map（宽松：认不出的值原样留下）

to_map(#{name := Name} = Msg, M) ->
    [fmt("'$to_map'(~ts, ~ts) ->\n", [record_pattern(Msg, M), q(Name)]),
     "    '$compact'([", join(", ", to_pairs(Msg, M)), "]);\n"].

to_pairs(#{fields := Fs, oneofs := Oneofs, ext_ranges := Ranges}, M) ->
    [pair(F, M) || #{oneof := none} = F <- Fs]
        ++ case maps:get(oneof_mode, M, tagged) of
               tagged -> [oneof_pair(O, I, OFs, M) || {{O, OFs}, I} <- indexed(Oneofs)];
               flat -> [pair(F, M) || {_, OFs} <- Oneofs, F <- OFs]
           end
        ++ ["{'$unknown', case U of <<>> -> undefined; _ -> U end}"]
        ++ case Ranges of
               [] -> [];
               _ -> ["{'$extensions', case E of #{} when map_size(E) =:= 0 -> undefined; _ -> E end}"]
           end.

record_pattern(#{name := Name, fields := Fs, oneofs := Oneofs, ext_ranges := Ranges}, M) ->
    Plain = [[q(FN), " = ", var(F)] || #{name := FN, oneof := none} = F <- Fs],
    OneofPs = case maps:get(oneof_mode, M, tagged) of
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
    Clauses = [["{", q(FN), ", X} -> {", q(FN), ", ", to_value(F, "X", M), "}"]
               || #{name := FN} = F <- OFs],
    ["{", q(O), ", case ", V, " of undefined -> undefined; ", join("; ", Clauses),
     "; Other -> Other end}"].

%% 值不是期望的形状（不是列表 / map）时原样留下
to_value(#{kind := map, value := Value}, V, M) ->
    case convert(Value, "MV", M) of
        none -> V;
        Expr -> ["case ", V, " of #{} -> #{MK => ", Expr, " || MK := MV <- ", V, "}; _ -> ", V, " end"]
    end;
to_value(#{repeated := true} = F, V, M) ->
    case convert(F, "X", M) of
        none -> V;
        Expr -> ["case ", V, " of [_ | _] -> [", Expr, " || X <- ", V, "]; _ -> ", V, " end"]
    end;
to_value(F, V, M) ->
    case convert(F, V, M) of
        none -> V;
        Expr -> ["case ", V, " of undefined -> undefined; _ -> ", Expr, " end"]
    end.

%% 单个消息值的转换表达式；不需要转换时 none
convert(#{kind := K, msg := {local, N}}, V, _M) when K =:= message; K =:= group ->
    fmt("'$to_map'(~ts, ~ts)", [V, q(N)]);
convert(#{kind := K, msg := {Mod, N}}, V, _M) when K =:= message; K =:= group ->
    case maps_msg_module(Mod) of
        true -> none;
        false -> fmt("~ts:'$to_map'(~ts, ~ts)", [q(Mod), V, q(N)])
    end;
convert(_F, _V, _M) -> none.

%%--------------------------------------------------------------------
%% map → record（输入来自 decode / JSON，形状已经正确）

from_map(#{name := Name} = Msg, M) ->
    [fmt("'$from_map'(#~ts{} = Rec, ~ts) -> Rec;\n", [q(Name), q(Name)]),
     fmt("'$from_map'(Map, ~ts) when is_map(Map) -> ", [q(Name)]),
     record(Msg, M), ";\n"].

record(#{name := Name, fields := Fs, oneofs := Oneofs, ext_ranges := Ranges}, M) ->
    Plain = [[q(FN), " = ", from_value(F, M)] || #{name := FN, oneof := none} = F <- Fs],
    Oneofs1 = case maps:get(oneof_mode, M, tagged) of
                  tagged -> [tagged_oneof(O, OFs, M) || {O, OFs} <- Oneofs];
                  flat -> [[q(FN), " = ", from_value(F, M)]
                           || {_, OFs} <- Oneofs, #{name := FN} = F <- OFs]
              end,
    Extra = ["'$unknown' = maps:get('$unknown', Map, <<>>)"]
        ++ case Ranges of [] -> []; _ -> ["'$extensions' = maps:get('$extensions', Map, #{})"] end,
    fmt("#~ts{~ts}", [q(Name), join(", ", Plain ++ Oneofs1 ++ Extra)]).

from_value(#{name := N, kind := map, value := V}, M) ->
    case from_item(V, "MV", M) of
        none -> ["maps:get(", q(N), ", Map, #{})"];
        Expr -> ["#{MK => ", Expr, " || MK := MV <- maps:get(", q(N), ", Map, #{})}"]
    end;
from_value(#{name := N, repeated := true} = F, M) ->
    case from_item(F, "X", M) of
        none -> ["maps:get(", q(N), ", Map, [])"];
        Expr -> ["[", Expr, " || X <- maps:get(", q(N), ", Map, [])]"]
    end;
from_value(#{name := N} = F, M) ->
    case from_item(F, "X", M) of
        none -> ["maps:get(", q(N), ", Map, ", default(F, M), ")"];
        Expr -> ["case maps:get(", q(N), ", Map, undefined) of undefined -> undefined; X -> ",
                 Expr, " end"]
    end.

tagged_oneof(O, OFs, M) ->
    Clauses = [["{", q(FN), ", X} -> {", q(FN), ", ", Expr, "}"]
               || #{name := FN} = F <- OFs, (Expr = from_item(F, "X", M)) =/= none],
    [q(O), " = case maps:get(", q(O), ", Map, undefined) of undefined -> undefined; ",
     [[C, "; "] || C <- Clauses], "Other -> Other end"].

from_item(#{kind := K, msg := {local, N}}, V, _M) when K =:= message; K =:= group ->
    fmt("'$from_map'(~ts, ~ts)", [V, q(N)]);
from_item(#{kind := K, msg := {Mod, N}}, V, _M) when K =:= message; K =:= group ->
    case maps_msg_module(Mod) of
        true -> none;
        false -> fmt("~ts:'$from_map'(~ts, ~ts)", [q(Mod), V, q(N)])
    end;
from_item(_F, _V, _M) -> none.

default(#{presence := implicit} = F, M) -> zero(F, M);
default(_F, _M) -> "undefined".

%% 自举模块没有 '$to_map' / '$from_map'；它们本来就是 map 表示，直接透传。
maps_msg_module(Mod) -> lists:member(Mod, bpc_gen_erl:bootstrapped_modules()).
