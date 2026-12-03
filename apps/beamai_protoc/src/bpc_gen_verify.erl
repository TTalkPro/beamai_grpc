-module(bpc_gen_verify).
-moduledoc """
生成 `verify_msg/2`：检查消息 map 的形状与值域，返回 `ok` 或
`{error, {Path, Reason}}`，Path 是从顶层到出错处的字段名列表。

检查：值的类型与范围（int32 等按位宽）、枚举原子是否已定义、repeated 是列表、
map 是 map、oneof 的 `{Field, Value}` 形状、required 字段、未知键。
""".

-export([functions/1]).

-import(bpc_gen_erl, [q/1, fmt/2, join/2]).

-doc "校验相关的全部函数文本。".
-spec functions(bpc_gen_erl:model()) -> iodata().
functions(#{messages := Msgs} = M) ->
    Real = [Msg || #{map_entry := false} = Msg <- Msgs],
    [case Real of
         [] -> [];
         _ -> "-spec verify_msg(term(), atom()) -> ok | {error, {[atom()], term()}}.\n"
     end,
     "verify_msg(Msg, Name) ->\n",
     verify_boundary(M), "\n",
     "    catch throw:{'$verify', P, R} -> {error, {lists:reverse(P), R}}\n",
     "    end.\n",
     "-doc false.\n-spec '$verify'(term(), atom(), [atom()]) -> ok.\n",
     [fmt("'$verify'(Msg, ~ts, P) -> v_~b(Msg, P);\n", [q(N), I]) || #{name := N, id := I} <- Real],
     "'$verify'(_Msg, Name, P) -> throw({'$verify', P, {unknown_message, Name}}).\n",
     [message(Msg, M) || Msg <- Real]].

verify_boundary(#{msg_format := F}) when F =:= records; F =:= native_records ->
    "    try '$verify'('$to_map'(Msg, Name), Name, []) of _ -> ok";
verify_boundary(_M) -> "    try '$verify'(Msg, Name, []) of _ -> ok".

message(#{id := Id, fields := Fs, oneofs := Oneofs}, M) ->
    Req = [q(FN) || #{required := true, name := FN} <- Fs],
    Clauses = [field(F, M) || #{oneof := none} = F <- Fs]
        ++ oneofs(Oneofs, M),
    [fmt("v_~b(Msg, P) when is_map(Msg) ->\n", [Id]),
     case Req of
         [] -> [];
         _ -> fmt("    _ = [throw({'$verify', P, {missing_required, F}}) || F <- [~ts], not is_map_key(F, Msg)],\n",
                  [join(", ", Req)])
     end,
     fmt("    maps:foreach(fun(K, V) -> vf_~b(K, V, P) end, Msg);\n", [Id]),
     fmt("v_~b(Msg, P) -> throw({'$verify', P, {not_a_map, Msg}}).\n", [Id]),
     [[fmt("vf_~b", [Id]), C, ";\n"] || C <- Clauses],
     fmt("vf_~b('$unknown', V, _P) when is_binary(V) -> ok;\n", [Id]),
     fmt("vf_~b('$extensions', V, _P) when is_map(V) -> ok;\n", [Id]),
     fmt("vf_~b(K, V, P) -> throw({'$verify', [K | P], {bad_value, V}}).\n", [Id])].

field(#{kind := map, name := FN, key := K, value := V}, M) ->
    fmt("(~ts, V, P) when is_map(V) -> maps:foreach(fun(MK, MV) -> ~ts, ~ts end, V)",
        [q(FN), check(K, "MK", fmt("[~ts | P]", [q(FN)]), M),
         check(V, "MV", fmt("[~ts | P]", [q(FN)]), M)]);
field(#{repeated := true, name := FN} = F, M) ->
    fmt("(~ts, V, P) when is_list(V) -> lists:foreach(fun(X) -> ~ts end, V)",
        [q(FN), check(F, "X", fmt("[~ts | P]", [q(FN)]), M)]);
field(#{name := FN} = F, M) ->
    fmt("(~ts, V, P) -> ~ts", [q(FN), check(F, "V", fmt("[~ts | P]", [q(FN)]), M)]).

oneofs(Oneofs, M) ->
    case maps:get(oneof_mode, M) of
        tagged ->
            [fmt("(~ts, {~ts, V}, P) -> ~ts", [q(O), q(FN), check(F, "V", fmt("[~ts, ~ts | P]", [q(FN), q(O)]), M)])
             || {O, OFs} <- Oneofs, #{name := FN} = F <- OFs];
        flat ->
            [field(F, M) || {_, OFs} <- Oneofs, F <- OFs]
    end.

check(#{kind := scalar, type := T}, V, P, _M) ->
    fmt("case '$vok_~ts'(~ts) of true -> ok; false -> throw({'$verify', ~ts, {bad_value, ~ts, ~ts}}) end",
        [T, V, P, T, V]);
check(#{kind := enum, enum := E}, V, P, M) ->
    fmt("try ~ts(~ts) of _ -> ok catch error:_ -> throw({'$verify', ~ts, {bad_enum, ~ts}}) end",
        [bpc_gen_encode:enum_fun(E, M), V, P, V]);
check(#{msg := {local, N}}, V, P, #{msg_ids := Ids}) ->
    fmt("v_~b(~ts, ~ts)", [maps:get(N, Ids), V, P]);
check(#{msg := {Mod, N}}, V, P, _M) ->
    fmt("~ts:'$verify'(~ts, ~ts, ~ts)", [q(Mod), V, q(N), P]).
