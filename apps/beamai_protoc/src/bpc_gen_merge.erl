-module(bpc_gen_merge).
-moduledoc """
生成 `merge_msgs/3`（protobuf MergeFrom 语义）：

- singular 标量 / 枚举：B 有就覆盖（隐式存在性字段 B 是零值时不覆盖）；
- repeated：拼接；map：合并（B 覆盖同键）；
- singular message：两边都有就递归合并；
- oneof：同一成员且是消息就递归合并，否则取 B 的；
- 未知字段拼接，扩展按字段号合并。
""".

-export([functions/1]).

-import(bpc_gen_erl, [q/1, fmt/2, join/2]).

-doc "合并相关的全部函数文本。".
-spec functions(bpc_gen_erl:model()) -> iodata().
functions(#{messages := Msgs} = M) ->
    Real = [Msg || #{map_entry := false} = Msg <- Msgs],
    [case Real of
         [] -> [];
         _ -> VT = bpc_gen_encode:value_type(M),
              ["-spec merge_msgs(", VT, ", ", VT, ", atom()) -> ", VT, ".\n"]
     end,
     merge_boundary(M), ".\n",
     "-doc false.\n-spec '$merge'(map(), map(), atom()) -> map().\n",
     [fmt("'$merge'(A, B, ~ts) -> m_~b(A, B);\n", [q(N), I]) || #{name := N, id := I} <- Real],
     "'$merge'(_A, _B, Name) -> erlang:error({protobuf_merge, unknown_message, #{message => Name}}).\n",
     [message(Msg, M) || Msg <- Real]].

message(#{id := Id, fields := Fs, oneofs := Oneofs}, M) ->
    Clauses = lists:append([field(F, M) || #{oneof := none} = F <- Fs])
        ++ lists:append([oneof(O, OFs, M) || {O, OFs} <- Oneofs]),
    [fmt("m_~b(A, B) -> maps:fold(fun mf_~b/3, A, B).\n", [Id, Id]),
     [[fmt("mf_~b", [Id]), C, ";\n"] || C <- Clauses],
     fmt("mf_~b('$unknown', V, #{'$unknown' := Old} = Acc) -> Acc#{'$unknown' := <<Old/binary, V/binary>>};\n", [Id]),
     fmt("mf_~b('$extensions', V, #{'$extensions' := Old} = Acc) -> Acc#{'$extensions' := maps:merge(Old, V)};\n", [Id]),
     fmt("mf_~b(K, V, Acc) -> Acc#{K => V}.\n", [Id])].

merge_boundary(#{msg_format := F}) when F =:= records; F =:= native_records ->
    "merge_msgs(A, B, Name) -> '$from_map'('$merge'('$to_map'(A, Name), '$to_map'(B, Name), Name), Name)";
merge_boundary(_M) -> "merge_msgs(A, B, Name) -> '$merge'(A, B, Name)".

field(#{kind := map, name := FN}, _M) ->
    [fmt("(~ts, V, #{~ts := Old} = Acc) -> Acc#{~ts := maps:merge(Old, V)}", [q(FN), q(FN), q(FN)])];
field(#{repeated := true, name := FN}, _M) ->
    [fmt("(~ts, V, #{~ts := Old} = Acc) -> Acc#{~ts := Old ++ V}", [q(FN), q(FN), q(FN)])];
field(#{kind := K, name := FN} = F, M) when K =:= message; K =:= group ->
    [fmt("(~ts, V, #{~ts := Old} = Acc) -> Acc#{~ts := ~ts}", [q(FN), q(FN), q(FN), call(F, M)])];
field(#{presence := implicit, name := FN} = F, M) ->
    [fmt("(~ts, V, Acc) when V =:= ~ts -> Acc", [q(FN), Z]) || Z <- zeros(F, M)];
field(_, _M) ->
    [].

oneof(O, OFs, M) ->
    case maps:get(oneof_mode, M) of
        tagged ->
            [fmt("(~ts, {~ts, V}, #{~ts := {~ts, Old}} = Acc) -> Acc#{~ts := {~ts, ~ts}}",
                 [q(O), q(FN), q(O), q(FN), q(O), q(FN), call(F, M)])
             || #{kind := K, name := FN} = F <- OFs, K =:= message orelse K =:= group];
        flat ->
            [case K =:= message orelse K =:= group of
                 true ->
                     fmt("(~ts, V, Acc) -> case Acc of #{~ts := Old} -> Acc#{~ts := ~ts}; #{} -> (maps:without([~ts], Acc))#{~ts => V} end",
                         [q(FN), q(FN), q(FN), call(F, M), others(FN, OFs), q(FN)]);
                 false ->
                     fmt("(~ts, V, Acc) -> (maps:without([~ts], Acc))#{~ts => V}",
                         [q(FN), others(FN, OFs), q(FN)])
             end || #{kind := K, name := FN} = F <- OFs]
    end.

others(FN, OFs) -> join(", ", [q(N) || #{name := N} <- OFs, N =/= FN]).

call(#{msg := {local, N}}, #{msg_ids := Ids}) -> fmt("m_~b(Old, V)", [maps:get(N, Ids)]);
call(#{msg := {Mod, N}}, _M) -> fmt("~ts:'$merge'(Old, V, ~ts)", [q(Mod), q(N)]).

zeros(#{kind := enum} = F, M) -> [bpc_gen_encode:zero(F, M), "0"];
zeros(#{kind := scalar, type := T} = F, M) when T =:= float; T =:= double ->
    [bpc_gen_encode:zero(F, M), "0"];
zeros(F, M) -> [bpc_gen_encode:zero(F, M)].
