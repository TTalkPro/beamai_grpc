-module(bpc_gen_decode).
-moduledoc """
生成解码函数（designs/protoc.md §8.4）。

每个消息一个二进制匹配循环 `d_<Id>(Bin, Acc, Depth, Opts, End)`，返回 `{Msg, Rest}`：

- `End` 是 `none`（长度前缀的消息，读到输入结束）或 END_GROUP 的 tag（group / DELIMITED，
  读到配对的 END_GROUP）；
- tag 整体（字段号 + wire type）按规范编码的字节写进函数头匹配（保持二进制匹配上下文）；
  非规范的过长 tag 规范化后重新进入；wire type 对不上的已知字段按未知字段处理；
- packable 的 repeated 字段 packed 与 expanded 都接受；
- closed 枚举的未知值连同 tag 放进 `'$unknown'`（packed 的逐个值单独放）；
- 重复出现的 singular message 字段合并，singular 标量取最后一个；
- 扩展范围内的字段号收进 `'$extensions'`（原始字节，`bpb_ext` 惰性解码）；
- 最后 `f_<Id>/2` 收尾：repeated 反转、隐式存在性字段补零值、map 字段补空 map、
  未知字段拼成二进制、required 检查。
""".

-export([functions/1]).

-import(bpc_gen_erl, [q/1, s/1, fmt/2, join/2]).
-import(bpc_gen_encode, [tag/2, wire_type/1, zero/2]).

-doc "解码相关的全部函数文本。".
-spec functions(bpc_gen_erl:model()) -> iodata().
functions(#{messages := Msgs, ext_msgs := XMsgs, enum_refs := Refs} = M) ->
    Real = [Msg || #{map_entry := false} = Msg <- Msgs],
    [api(Real, M),
     [message(Msg, M) || Msg <- Real ++ XMsgs],
     ext_api(XMsgs),
     [enum_decoder(E) || E <- maps:values(Refs)]].

api(Real, M) ->
    [case Real of
         [] -> [];
         _ -> ["-spec decode_msg(binary(), atom()) -> ", bpc_gen_encode:value_type(M), ".\n",
               "-spec decode_msg(binary(), atom(), list() | map()) -> ", bpc_gen_encode:value_type(M), ".\n"]
     end,
     "decode_msg(Bin, Name) -> decode_msg(Bin, Name, []).\n",
     "decode_msg(Bin, Name, Opts) when is_binary(Bin) ->\n",
     "    O = '$dopts'(Opts),\n",
     "    {Msg, _} = '$decode'(Bin, Name, maps:get(max_depth, O), O, none),\n",
     decode_boundary(M), ".\n",
     "-doc false.\n-spec '$decode'(binary(), atom(), non_neg_integer(), map(), none | pos_integer()) -> {map(), binary()}.\n",
     [fmt("'$decode'(Bin, ~ts, D, O, End) -> d_~b(Bin, #{}, D, O, End);\n", [q(N), I])
      || #{name := N, id := I} <- Real],
     "'$decode'(_Bin, Name, _D, _O, _End) -> erlang:error({protobuf_decode, unknown_message, #{message => Name}}).\n"].

decode_boundary(#{msg_format := F}) when F =:= records; F =:= native_records ->
    "    '$from_map'(Msg, Name)";
decode_boundary(_M) -> "    Msg".

ext_api([]) -> [];
ext_api(XMsgs) ->
    ["-doc false.\n",
     [fmt("'$decode_ext'(~ts, Bin, D, O) -> {M, _} = d_~b(Bin, #{}, D, O, none), maps:get(~ts, M, undefined);\n",
          [q(N), I, q(N)])
      || #{name := N, id := I} <- XMsgs],
     "'$decode_ext'(Name, _Bin, _D, _O) -> erlang:error({protobuf_decode, unknown_extension, #{extension => Name}}).\n"].

%%--------------------------------------------------------------------

message(#{id := Id, name := Name, fields := Fs} = Msg, M) ->
    %% 已知字段的 tag（规范编码）直接在函数头匹配，二进制匹配上下文一路保持；
    %% 非规范（过长）的 tag 和 END_GROUP、未知字段走最后一条的 '$dv'
    Clauses = [{list_to_integer(K), Rest} || [["{", K, ", R}"] | Rest] <- lists:append([clauses(F, Msg, M) || F <- Fs])],
    Keys = [K || {K, _} <- Clauses],
    [fmt("d_~b(<<>>, A, _D, O, none) -> {f_~b(A, O), <<>>};\n", [Id, Id]),
     fmt("d_~b(<<>>, _A, _D, _O, _End) -> '$egroup'(~ts);\n", [Id, q(Name)]),
     [head_clause(Id, K, Rest) || {K, Rest} <- Clauses],
     fmt("d_~b(Bin, A, D, O, End) ->\n    case '$dtag'(Bin) of\n", [Id]),
     "        {End, R} -> ", fmt("{f_~b(A, O), R};\n", [Id]),
     case Keys of
         [] -> [];
         _ -> ["        {Key, R} when ", join("; ", [["Key =:= ", integer_to_list(K)] || K <- Keys]),
               fmt(" -> d_~b(<<('$v'(Key))/binary, R/binary>>, A, D, O, End);\n", [Id])]
     end,
     "        {Key, R} -> ", unknown(Msg, M), "\n",
     "    end.\n",
     [entry_fun(F, Msg, M) || #{kind := map} = F <- Fs],
     [packed_enum_fun(F, Msg, M) || #{kind := enum, packable := true} = F <- Fs],
     finish(Msg, M)].

%% 一条函数头子句：没用到的参数加下划线（避免编译告警）
head_clause(Id, Key, Rest) ->
    Body = unicode:characters_to_binary(Rest),
    Used = fun(V) -> re:run(Body, ["\\b", V, "\\b"], [{capture, none}]) =:= match end,
    Arg = fun(V) -> case Used(V) of true -> V; false -> ["_", V] end end,
    Tag = join(", ", [integer_to_list(B) || <<B>> <= bpb_wire:encode_varint(Key)]),
    BinVar = case Used("Bin") of true -> " = Bin"; false -> "" end,
    [fmt("d_~b(<<~ts, R/binary>>~ts, ~ts, ~ts, ~ts, ~ts)", [Id, Tag, BinVar, Arg("A"), Arg("D"), Arg("O"), Arg("End")]),
     Rest, ";\n"].

unknown(#{id := Id, name := Name, ext_ranges := Ranges} = Msg, M) ->
    Skip = fmt("R1 = '$skip'(Key, R, D, ~ts)", [q(Name)]),
    Keep = maps:get(preserve_unknown, M) andalso not maps:get(synthetic, Msg),
    case {Keep, Ranges} of
        {false, []} ->
            [Skip, fmt(", d_~b(R1, A, D, O, End)", [Id])];
        {_, []} ->
            [Skip, fmt(", d_~b(R1, '$unk'('$raw'(Bin, R1), A, O), D, O, End)", [Id])];
        _ ->
            Conds = join(" orelse ", [fmt("(FN >= ~b andalso FN < ~b)", [S, E]) || {S, E} <- Ranges]),
            Other = case Keep of
                        true -> "'$unk'('$raw'(Bin, R1), A, O)";
                        false -> "A"
                    end,
            [Skip, ", FN = Key bsr 3, ",
             fmt("A1 = case ~ts of true -> '$xunk'(FN, '$raw'(Bin, R1), A); false -> ~ts end, ",
                 [Conds, Other]),
             fmt("d_~b(R1, A1, D, O, End)", [Id])]
    end.

%% 一个字段的 case 子句（packable 的有两条）
clauses(#{kind := map, number := N} = F, #{id := Id} = Msg, M) ->
    #{name := FN, value := Val} = F,
    Store = fmt("A#{~ts => (maps:get(~ts, A, #{}))#{MK => MV}}", [q(FN), q(FN)]),
    Body = case Val of
               #{kind := enum, enum := E} ->
                   case closed(E, M) of
                       true ->
                           fmt("case MV of _ when is_integer(MV) -> ~ts; _ -> ~ts end",
                               [unk_raw(Msg, M), Store]);
                       false -> Store
                   end;
               _ -> Store
           end,
    [[key(N, 2), " -> {B, R1} = '$dlen'(R), {MK, MV} = ", entry_name(Id, N), "(B, D, O), ",
      fmt("d_~b(R1, ~ts, D, O, End)", [Id, Body])]];
clauses(#{kind := enum, packable := true, number := N} = F, #{id := Id} = Msg, M) ->
    [single(F, Msg, M),
     [key(N, 2), " -> {B, R1} = '$dlen'(R), ",
      fmt("A1 = lists:foldr(fun(I, Ac) -> ~ts(I, Ac, O) end, A, '$dp_varint'(B, [])), ",
          [packed_enum_name(Id, N)]),
      fmt("d_~b(R1, A1, D, O, End)", [Id])]];
clauses(#{kind := scalar, packable := true, number := N, name := FN, type := T} = F,
        #{id := Id} = Msg, M) ->
    [single(F, Msg, M),
     [key(N, 2), " -> {B, R1} = '$dlen'(R), ",
      fmt("d_~b(R1, A#{~ts => '$dp_~ts'(B, maps:get(~ts, A, []))}, D, O, End)",
          [Id, q(FN), atom_to_list(T), q(FN)])]];
clauses(F, Msg, M) ->
    [single(F, Msg, M)].

single(#{number := N} = F, #{id := Id} = Msg, M) ->
    {Stmts, V} = read(F, Msg, M),
    Body = case F of
               #{kind := enum, enum := E} ->
                   case closed(E, M) of
                       true -> fmt("case ~ts of _ when is_integer(~ts) -> ~ts; _ -> ~ts end",
                                   [V, V, unk_raw(Msg, M), store(F, V, M)]);
                       false -> store(F, V, M)
                   end;
               _ -> store(F, V, M)
           end,
    [key(N, case F of #{kind := group} -> 3; _ -> wire_type(F) end), " -> ", Stmts,
     fmt("d_~b(R1, ~ts, D, O, End)", [Id, Body])].

%% 未知字段：整个字段（Bin 开头到 R1）
unk_raw(Msg, M) ->
    case maps:get(preserve_unknown, M) andalso not maps:get(synthetic, Msg) of
        true -> "'$unk'('$raw'(Bin, R1), A, O)";
        false -> "A"
    end.

key(N, W) -> ["{", integer_to_list((N bsl 3) bor W), ", R}"].

%% 读一个值：返回 {语句文本（以 ", " 结尾）, 值变量}；剩余输入在 R1
read(#{kind := scalar, type := T} = F, Msg, _M) ->
    case T of
        _ when T =:= int32; T =:= int64; T =:= uint32; T =:= uint64; T =:= sint32;
               T =:= sint64; T =:= bool ->
            {["{V0, R1} = '$dv'(R), V = ", conv(T, "V0"), ", "], "V"};
        fixed32 -> {"{V, R1} = '$fx32'(R), ", "V"};
        sfixed32 -> {"{V, R1} = '$sfx32'(R), ", "V"};
        fixed64 -> {"{V, R1} = '$fx64'(R), ", "V"};
        sfixed64 -> {"{V, R1} = '$sfx64'(R), ", "V"};
        float -> {"{V, R1} = '$df32'(R), ", "V"};
        double -> {"{V, R1} = '$df64'(R), ", "V"};
        bytes -> {"{V, R1} = '$dlen'(R), ", "V"};
        string ->
            case maps:get(utf8, F) of
                true -> {fmt("{V0, R1} = '$dlen'(R), V = '$utf8'(V0, ~ts, ~ts), ",
                             [q(maps:get(name, Msg)), q(maps:get(name, F))]), "V"};
                false -> {"{V, R1} = '$dlen'(R), ", "V"}
            end
    end;
read(#{kind := enum, enum := E}, _Msg, M) ->
    {["{V0, R1} = '$dv'(R), V = ", enum_fun(E, M), "('$i32'(V0)), "], "V"};
read(#{kind := message} = F, #{name := Name}, M) ->
    {["{B, R1} = '$dlen'(R), {V, _} = ", sub(F, "B", fmt("'$depth'(D, ~ts)", [q(Name)]), "none", M),
      ", "], "V"};
read(#{kind := group, number := N} = F, #{name := Name}, M) ->
    {["{V, R1} = ", sub(F, "R", fmt("'$depth'(D, ~ts)", [q(Name)]),
                        integer_to_list((N bsl 3) bor 4), M), ", "], "V"}.

conv(int32, V) -> ["'$i32'(", V, ")"];
conv(int64, V) -> ["'$i64'(", V, ")"];
conv(uint32, V) -> ["'$u32'(", V, ")"];
conv(uint64, V) -> V;
conv(sint32, V) -> ["'$dzz32'(", V, ")"];
conv(sint64, V) -> ["'$dzz64'(", V, ")"];
conv(bool, V) -> [V, " =/= 0"].

sub(#{msg := {local, N}}, Bin, D, End, #{msg_ids := Ids}) ->
    fmt("d_~b(~ts, #{}, ~ts, O, ~ts)", [maps:get(N, Ids), Bin, D, End]);
sub(#{msg := {Mod, N}}, Bin, D, End, _M) ->
    fmt("~ts:'$decode'(~ts, ~ts, ~ts, O, ~ts)", [q(Mod), Bin, q(N), D, End]).

merge(#{msg := {local, N}}, Old, New, #{msg_ids := Ids}) ->
    fmt("m_~b(~ts, ~ts)", [maps:get(N, Ids), Old, New]);
merge(#{msg := {Mod, N}}, Old, New, _M) ->
    fmt("~ts:'$merge'(~ts, ~ts, ~ts)", [q(Mod), Old, New, q(N)]).

%% 把值存进累加器 A 的表达式
store(#{repeated := true, name := FN}, V, _M) ->
    fmt("A#{~ts => [~ts | maps:get(~ts, A, [])]}", [q(FN), V, q(FN)]);
store(#{oneof := O, name := FN, kind := K} = F, V, M) when O =/= none ->
    IsMsg = K =:= message orelse K =:= group,
    case maps:get(oneof_mode, M) of
        tagged when IsMsg ->
            fmt("case A of #{~ts := {~ts, Old}} -> A#{~ts := {~ts, ~ts}}; #{} -> A#{~ts => {~ts, ~ts}} end",
                [q(O), q(FN), q(O), q(FN), merge(F, "Old", V, M), q(O), q(FN), V]);
        tagged ->
            fmt("A#{~ts => {~ts, ~ts}}", [q(O), q(FN), V]);
        flat ->
            Others = [q(ON) || #{name := ON} <- oneof_members(O, M, F), ON =/= FN],
            Base = case Others of
                       [] -> "A";
                       _ -> ["(maps:without([", join(", ", Others), "], A))"]
                   end,
            case IsMsg of
                true -> fmt("case A of #{~ts := Old} -> A#{~ts := ~ts}; #{} -> ~ts#{~ts => ~ts} end",
                            [q(FN), q(FN), merge(F, "Old", V, M), Base, q(FN), V]);
                false -> fmt("~ts#{~ts => ~ts}", [Base, q(FN), V])
            end
    end;
store(#{kind := K, name := FN} = F, V, M) when K =:= message; K =:= group ->
    fmt("case A of #{~ts := Old} -> A#{~ts := ~ts}; #{} -> A#{~ts => ~ts} end",
        [q(FN), q(FN), merge(F, "Old", V, M), q(FN), V]);
store(#{name := FN}, V, _M) ->
    fmt("A#{~ts => ~ts}", [q(FN), V]).

oneof_members(O, #{messages := Msgs}, #{full := FFull}) ->
    hd([OFs || #{oneofs := Os, full := MF} <- Msgs, {ON, OFs} <- Os, ON =:= O,
               binary:longest_common_prefix([MF, FFull]) =:= byte_size(MF)]).

%%--------------------------------------------------------------------
%% map entry

entry_name(Id, N) -> fmt("dm_~b_~b", [Id, N]).

entry_fun(#{number := N, key := K, value := V}, #{id := Id, name := Name} = Msg, M) ->
    F = entry_name(Id, N),
    VDefault = case V of
                   #{kind := K2} when K2 =:= message; K2 =:= group -> "'$none'";
                   _ -> entry_zero(V, M)
               end,
    {KS, KV} = read(K, Msg, M),
    {VS, VV} = read(V, Msg, M),
    Fin = case VDefault of
              "'$none'" ->
                  [fmt("~ts(<<>>, MK, '$none', D, O) -> {MK, element(1, ~ts)};\n",
                       [F, sub(V, "<<>>", "D", "none", M)])];
              _ -> []
          end,
    [fmt("~ts(B, D, O) -> ~ts(B, ~ts, ~ts, D, O).\n", [F, F, entry_zero(K, M), VDefault]),
     Fin,
     fmt("~ts(<<>>, MK, MV, _D, _O) -> {MK, MV};\n", [F]),
     fmt("~ts(Bin, MK, MV, D, O) ->\n    case '$dtag'(Bin) of\n", [F]),
     "        ", key(1, wire_type(K)), " -> ", KS, fmt("~ts(R1, ~ts, MV, D, O);\n", [F, KV]),
     "        ", key(2, case V of #{kind := group} -> 3; _ -> wire_type(V) end), " -> ", VS,
     fmt("~ts(R1, MK, ~ts, D, O);\n", [F, VV]),
     fmt("        {Key, R} -> R1 = '$skip'(Key, R, D, ~ts), ~ts(R1, MK, MV, D, O)\n", [q(Name), F]),
     "    end.\n"].

entry_zero(#{kind := enum, enum := E}, #{enum_refs := Refs}) ->
    #{values := [{A, _} | _] = Vs} = maps:get(E, Refs),
    case [X || {X, 0} <- Vs] of
        [Z | _] -> q(Z);
        [] -> q(A)
    end;
entry_zero(F, M) -> zero(F, M).

%%--------------------------------------------------------------------
%% packed 枚举：逐个值，closed 的未知值单独作为未知字段

packed_enum_name(Id, N) -> fmt("pe_~b_~b", [Id, N]).

packed_enum_fun(#{number := N, enum := E, name := FN}, #{id := Id} = Msg, M) ->
    F = packed_enum_name(Id, N),
    Store = fmt("A#{~ts => [V | maps:get(~ts, A, [])]}", [q(FN), q(FN)]),
    Keep = maps:get(preserve_unknown, M) andalso not maps:get(synthetic, Msg),
    Body = case closed(E, M) of
               true when Keep ->
                   fmt("case V of _ when is_integer(V) -> '$unk'(<<~ts/binary, ('$v'(I))/binary>>, A, O); _ -> ~ts end",
                       [tag_bin(N, 0), Store]);
               true -> fmt("case V of _ when is_integer(V) -> A; _ -> ~ts end", [Store]);
               false -> Store
           end,
    Args = case closed(E, M) andalso Keep of
               true -> "I, A, O";
               false -> "I, A, _O"
           end,
    fmt("~ts(~ts) -> V = ~ts('$i32'(I)), ~ts.\n", [F, Args, enum_fun(E, M), Body]).

tag_bin(N, W) -> tag(N, W).

%%--------------------------------------------------------------------
%% 收尾

finish(#{id := Id, name := Name, fields := Fs, ext_ranges := Ranges} = Msg, M) ->
    Lists = [FN || #{repeated := true, kind := K, name := FN} <- Fs, K =/= map],
    Defaults = [[q(FN), " => #{}"] || #{kind := map, name := FN} <- Fs]
        ++ [[q(FN), " => ", entry_zero(F, M)]
            || #{presence := implicit, repeated := false, oneof := none, name := FN} = F <- Fs,
               maps:get(kind, F) =/= map],
    Req = [q(FN) || #{required := true, name := FN} <- Fs],
    Steps0 = [fmt("A~b = case A~b of #{~ts := L~b} -> A~b#{~ts := lists:reverse(L~b)}; #{} -> A~b#{~ts => []} end",
                  [I, I - 1, q(FN), I, I - 1, q(FN), I, I - 1, q(FN)])
              || {I, FN} <- lists:zip(lists:seq(1, length(Lists)), Lists)],
    K0 = length(Lists),
    {Steps1, K1} = case Defaults of
                       [] -> {[], K0};
                       _ -> {[fmt("A~b = maps:merge(#{~ts}, A~b)", [K0 + 1, join(", ", Defaults), K0])],
                             K0 + 1}
                   end,
    Last0 = fmt("A~b", [K1]),
    Last1 = case maps:get(preserve_unknown, M) andalso not maps:get(synthetic, Msg) of
                true -> ["'$fin_unk'(", Last0, ")"];
                false -> Last0
            end,
    Last2 = case Ranges of
                [] -> Last1;
                _ -> ["'$fin_ext'(", Last1, ")"]
            end,
    {Last, OArg} = case Req of
                       [] -> {Last2, "_O"};
                       _ -> {fmt("'$req'(~ts, [~ts], ~ts, O)", [Last2, join(", ", Req), q(Name)]), "O"}
                   end,
    [fmt("f_~b(A0, ~ts) ->\n    ", [Id, OArg]), join(",\n    ", Steps0 ++ Steps1 ++ [Last]), ".\n"].

%%--------------------------------------------------------------------
%% 枚举：整数 → 原子（别名取第一个）；未知值原样返回整数

enum_fun(E, #{enum_refs := Refs}) ->
    ["de_", s(maps:get(id, maps:get(E, Refs)))].

closed(E, #{enum_refs := Refs}) ->
    maps:get(closed, maps:get(E, Refs)).

enum_decoder(#{id := Id, values := Vs}) ->
    Firsts = lists:ukeysort(2, Vs),
    Ordered = [X || {_, V} = X <- Vs, lists:keyfind(V, 2, Firsts) =:= X],
    [[fmt("de_~b(~b) -> ~ts;\n", [Id, V, q(A)]) || {A, V} <- Ordered],
     fmt("de_~b(V) -> V.\n", [Id])].
