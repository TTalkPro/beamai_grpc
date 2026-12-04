-module(bpc_gen_types).
-moduledoc """
生成 `-type` 声明与 `.hrl`（designs/protoc.md §8.1、§8.2）。

每个消息、枚举一个类型，名字就是全限定名（`'pkg.Msg'()`）。map entry 是合成类型，
不单独出类型。`.hrl` 里是同样的类型加上枚举值宏（`?'pkg.Enum.VALUE'` 展开为整数）。
""".

-export([types/1, type_names/1, hrl/1, field_type/2]).

-import(bpc_gen_erl, [q/1, fmt/2, join/2]).

-doc "本模块导出的类型名。".
-spec type_names(bpc_gen_erl:model()) -> [atom()].
type_names(#{messages := Msgs, enums := Enums}) ->
    [N || #{name := N, map_entry := false} <- Msgs] ++ [N || #{name := N} <- Enums].

-doc "模块里的 `-type` 声明。".
-spec types(bpc_gen_erl:model()) -> iodata().
types(#{messages := Msgs, enums := Enums} = M) ->
    [[enum_type(E) || E <- Enums],
     [msg_type(Msg, M) || #{map_entry := false} = Msg <- Msgs]].

enum_type(#{name := N, values := Vs, closed := Closed}) ->
    Atoms = lists:usort([A || {A, _} <- Vs]),
    Alts = [q(A) || A <- Atoms] ++ case Closed of
                                       true -> [];
                                       false -> ["integer()"]
                                   end,
    fmt("-type ~ts() :: ~ts.\n", [q(N), join(" | ", Alts)]).

msg_type(#{name := N} = Msg, M) ->
    case maps:get(msg_format, M, maps) of
        maps -> map_msg_type(Msg, M);
        _ -> fmt("-type ~ts() :: #'~ts'{}.\n", [q(N), N])
    end.

map_msg_type(#{name := N, fields := Fs, oneofs := Oneofs, ext_ranges := Ranges}, M) ->
    Plain = [[q(FN), " => ", field_type(F, M)] || #{name := FN, oneof := none} = F <- Fs],
    OneofTs = case maps:get(oneof_mode, M) of
                  tagged ->
                      [[q(O), " => ", join(" | ", [["{", q(FN), ", ", value_type(F, M), "}"]
                                                   || #{name := FN} = F <- OFs])]
                       || {O, OFs} <- Oneofs];
                  flat ->
                      [[q(FN), " => ", value_type(F, M)] || {_, OFs} <- Oneofs,
                                                            #{name := FN} = F <- OFs]
              end,
    Extra = ["'$unknown' => binary()"]
        ++ case Ranges of
               [] -> [];
               _ -> ["'$extensions' => #{pos_integer() => term()}"]
           end,
    fmt("-type ~ts() :: #{~ts}.\n", [q(N), join(", ", Plain ++ OneofTs ++ Extra)]).

-doc "字段值的类型（repeated 是列表，map 是 map）。".
-spec field_type(bpc_gen_erl:field(), bpc_gen_erl:model()) -> iodata().
field_type(#{kind := map, key := K, value := V}, M) ->
    ["#{", value_type(K, M), " => ", value_type(V, M), "}"];
field_type(#{repeated := true} = F, M) ->
    ["[", value_type(F, M), "]"];
field_type(F, M) ->
    value_type(F, M).

value_type(#{kind := scalar, type := T}, _M) -> scalar_type(T);
value_type(#{kind := enum, enum := E}, M) ->
    #{enum_refs := Refs, mods := Mods, file := File} = M,
    #{file := EFile, name := EN} = maps:get(E, Refs),
    case EFile =:= File of
        true -> [q(EN), "()"];
        false -> [q(maps:get(EFile, Mods)), ":", q(EN), "()"]
    end;
value_type(#{msg := {local, N}}, _M) -> [q(N), "()"];
value_type(#{msg := {Mod, N}}, _M) -> [q(Mod), ":", q(N), "()"].

scalar_type(T) when T =:= int32; T =:= int64; T =:= sint32; T =:= sint64; T =:= sfixed32;
                    T =:= sfixed64 -> "integer()";
scalar_type(T) when T =:= uint32; T =:= uint64; T =:= fixed32; T =:= fixed64 ->
    "non_neg_integer()";
scalar_type(bool) -> "boolean()";
scalar_type(T) when T =:= float; T =:= double -> "float() | infinity | '-infinity' | nan";
scalar_type(string) -> "unicode:unicode_binary()";
scalar_type(bytes) -> "binary()".

-doc "`.hrl`：类型 + 枚举值宏，带 include guard。".
-spec hrl(bpc_gen_erl:model()) -> iodata().
hrl(#{module := Mod, file := File, enums := Enums} = M) ->
    Guard = string:uppercase(atom_to_list(Mod)) ++ "_HRL",
    Text = [fmt("%% 由 beamai_protoc 从 ~ts 生成，不要手工修改。\n", [File]),
            fmt("-ifndef(~s).\n-define(~s, true).\n\n", [Guard, Guard]),
            case bpc_gen_records:header(M) of
                [] -> [];
                RecHeader -> [RecHeader, "\n"]
            end,
            types(M), "\n",
            [[fmt("-define(~ts, ~b).\n", [q(list_to_atom(atom_to_list(EN) ++ "." ++ atom_to_list(A))), V])
              || {A, V} <- Vs]
             || #{name := EN, values := Vs} <- Enums],
            "\n-endif.\n"],
    unicode:characters_to_binary(Text).
