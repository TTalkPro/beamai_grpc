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
- 累加器一开始就是 `i_<Id>()`：隐式存在性字段的零值、repeated 的 `[]`、map 字段的 `#{}` 都先放好，
  这些字段读到时用 `:=` 更新（map 的形状不变，不用收尾再 `maps:merge`）；显式存在性字段读到才加；
- 常见的短值直接在函数头里匹配：1 字节的 varint、定长整数 / 浮点、长度前缀 1 字节的 bytes / string、
  1～2 字节的子消息 / map entry，不经 `'$dv'` / `'$dlen'` 返回元组；更长的落到通用子句。字段超过
  64 个的消息不加这些子句（子句数成倍增加时 erlc 编译时间超线性增长）；
- 最后 `f_<Id>/2` 收尾：repeated 反转、未知字段拼成二进制、required 检查。
""".

-export([functions/1, inline/1]).

-import(bpc_gen_erl, [q/1, s/1, fmt/2, join/2]).
-import(bpc_gen_encode, [tag/2, wire_type/1, zero/2]).

-define(FAST_MAX_FIELDS, 64).

-doc "解码里值得内联的本模块函数（累加器初值 `i_<Id>/0`）。".
-spec inline(bpc_gen_erl:model()) -> [string()].
inline(#{messages := Msgs, ext_msgs := XMsgs}) ->
    [fmt("i_~b/0", [I]) || #{id := I, map_entry := false} <- Msgs] ++ [fmt("i_~b/0", [I]) || #{id := I} <- XMsgs].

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
     "decode_msg(Bin, Name) when is_binary(Bin) ->\n",
     "    {Msg, _} = '$decode'(Bin, Name, 100, #{max_depth => 100, discard_unknown => false, check_required => true}, none),\n",
     decode_boundary(M), ";\n",
     "decode_msg(Bin, Name) -> decode_msg(Bin, Name, []).\n",
     "decode_msg(Bin, Name, Opts) when is_binary(Bin) ->\n",
     "    O = '$dopts'(Opts),\n",
     "    {Msg, _} = '$decode'(Bin, Name, maps:get(max_depth, O), O, none),\n",
     decode_boundary(M), ".\n",
     "-doc false.\n-spec '$decode'(binary(), atom(), non_neg_integer(), map(), none | pos_integer()) -> {map(), binary()}.\n",
     [fmt("'$decode'(Bin, ~ts, D, O, End) -> d_~b(Bin, i_~b(), D, O, End);\n", [q(N), I, I])
      || #{name := N, id := I} <- Real],
     "'$decode'(_Bin, Name, _D, _O, _End) -> erlang:error({protobuf_decode, unknown_message, #{message => Name}}).\n"].

decode_boundary(#{msg_format := F}) when F =:= records; F =:= native_records ->
    "    '$from_map'(Msg, Name)";
decode_boundary(_M) -> "    Msg".

ext_api([]) -> [];
ext_api(XMsgs) ->
    ["-doc false.\n",
     [fmt("'$decode_ext'(~ts, Bin, D, O) -> {M, _} = d_~b(Bin, i_~b(), D, O, none), maps:get(~ts, M, undefined);\n",
          [q(N), I, I, q(N)])
      || #{name := N, id := I} <- XMsgs],
     "'$decode_ext'(Name, _Bin, _D, _O) -> erlang:error({protobuf_decode, unknown_extension, #{extension => Name}}).\n"].

%%--------------------------------------------------------------------

message(#{id := Id, name := Name, fields := Fs} = Msg, M) ->
    %% 已知字段的 tag（规范编码）直接在函数头匹配，二进制匹配上下文一路保持；
    %% 非规范（过长）的 tag 和 END_GROUP、未知字段走最后一条的 '$dv'
    Clauses = lists:append([clauses(F, Msg, M) || F <- Fs]),
    Keys = lists:usort([K || {K, _, _} <- Clauses]),
    [init(Msg, M),
     fmt("d_~b(<<>>, A, _D, O, none) -> {f_~b(A, O), <<>>};\n", [Id, Id]),
     fmt("d_~b(<<>>, _A, _D, _O, _End) -> '$egroup'(~ts);\n", [Id, q(Name)]),
     [head_clause(Id, K, Tail, Rest) || {K, Tail, Rest} <- Clauses],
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

%% 累加器初值：先放好不需要记录存在性的字段
init(#{id := Id, fields := Fs}, M) ->
    Es = [[q(FN), " => ", preset_value(F, M)] || #{name := FN} = F <- Fs, preset(F)],
    fmt("i_~b() -> #{~ts}.\n", [Id, join(", ", Es)]).

preset(#{kind := map}) -> true;
preset(#{repeated := true}) -> true;
preset(#{presence := implicit, oneof := none}) -> true;
preset(_) -> false.

preset_value(#{kind := map}, _M) -> "#{}";
preset_value(#{repeated := true}, _M) -> "[]";
preset_value(F, M) -> entry_zero(F, M).

%% 一条函数头子句：没用到的参数加下划线（避免编译告警）；Tail 是 tag 之后的二进制模式
head_clause(Id, Key, Tail, Rest) ->
    Body = unicode:characters_to_binary(Rest),
    Used = fun(V) -> re:run(Body, ["\\b", V, "\\b"], [{capture, none}]) =:= match end,
    Arg = fun(V) -> case Used(V) of true -> V; false -> ["_", V] end end,
    Tag = join(", ", [integer_to_list(B) || <<B>> <= bpb_wire:encode_varint(Key)]),
    BinVar = case Used("Bin") of true -> " = Bin"; false -> "" end,
    [fmt("d_~b(<<~ts, ~ts>>~ts, ~ts, ~ts, ~ts, ~ts)", [Id, Tag, Tail, BinVar, Arg("A"), Arg("D"), Arg("O"), Arg("End")]),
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
    Store = fmt("A#{~ts := (map_get(~ts, A))#{MK => MV}}", [q(FN), q(FN)]),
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
    Rest = ["{MK, MV} = ", entry_name(Id, N), "(B, D, O), ", fmt("d_~b(R1, ~ts, D, O, End)", [Id, Body])],
    [{key(N, 2), len_pat(L, "B"), [" -> ", Rest]} || L <- [1, 2]]
        ++ [{key(N, 2), "R/binary", [" -> {B, R1} = '$dlen'(R), ", Rest]}];
clauses(#{kind := enum, packable := true, number := N} = F, #{id := Id} = Msg, M) ->
    single(F, Msg, M) ++
        [{key(N, 2), "R/binary",
          [" -> {B, R1} = '$dlen'(R), ",
           fmt("A1 = lists:foldr(fun(I, Ac) -> ~ts(I, Ac, O) end, A, '$dp_varint'(B, [])), ",
               [packed_enum_name(Id, N)]),
           fmt("d_~b(R1, A1, D, O, End)", [Id])]}];
clauses(#{kind := scalar, packable := true, number := N, name := FN, type := T} = F,
        #{id := Id} = Msg, M) ->
    single(F, Msg, M) ++
        [{key(N, 2), "R/binary",
          [" -> {B, R1} = '$dlen'(R), ",
           fmt("d_~b(R1, A#{~ts := '$dp_~ts'(B, map_get(~ts, A))}, D, O, End)",
               [Id, q(FN), atom_to_list(T), q(FN)])]}];
clauses(F, Msg, M) ->
    single(F, Msg, M).

single(#{number := N} = F, #{fields := Fs} = Msg, M) ->
    K = key(N, case F of #{kind := group} -> 3; _ -> wire_type(F) end),
    %% 字段很多的消息不加快速子句：子句数成倍增加时 erlc 编译二进制匹配的时间超线性增长
    Fast = case length(Fs) =< ?FAST_MAX_FIELDS of
               true -> fast(F, Msg, M);
               false -> []
           end,
    [{K, Tail, one(F, Stmts, V, Msg, M)} || {Tail, Stmts, V} <- Fast]
        ++ [{K, "R/binary", one(F, S, V, Msg, M)} || {S, V} <- [read(F, Msg, M)]].

%% 函数头里直接匹配的短值：{tag 之后的模式, 语句, 值}
fast(#{kind := scalar, type := T}, _Msg, _M)
  when T =:= int32; T =:= int64; T =:= uint32; T =:= uint64; T =:= sint32; T =:= sint64; T =:= bool ->
    [{"0:1, V0:7, R1/binary", "", small_conv(T, "V0")}];
fast(#{kind := enum, enum := E}, _Msg, M) ->
    %% 值要先绑定：closed 枚举的子句体在守卫里用它
    [{"0:1, V0:7, R1/binary", ["V = ", enum_fun(E, M), "(V0), "], "V"}];
fast(#{kind := scalar, type := bytes}, _Msg, _M) ->
    [{len_pat(1, "V"), "", "V"}];
fast(#{kind := scalar, type := string} = F, Msg, _M) ->
    case maps:get(utf8, F) of
        true -> [{len_pat(L, "V0"),
                  fmt("V = '$utf8'(V0, ~ts, ~ts), ", [q(maps:get(name, Msg)), q(maps:get(name, F))]), "V"}
                 || L <- [1]];
        false -> [{len_pat(1, "V"), "", "V"}]
    end;
fast(#{kind := message} = F, #{name := Name}, M) ->
    [{len_pat(L, "B"), ["{V, _} = ", sub(F, "B", fmt("'$depth'(D, ~ts)", [q(Name)]), "none", M), ", "], "V"}
     || L <- [1, 2]];
fast(#{kind := scalar, type := T}, _Msg, _M)
  when T =:= fixed32; T =:= sfixed32; T =:= fixed64; T =:= sfixed64 ->
    {Bits, Sign} = case T of
                       fixed32 -> {"32", "unsigned"};
                       sfixed32 -> {"32", "signed"};
                       fixed64 -> {"64", "unsigned"};
                       sfixed64 -> {"64", "signed"}
                   end,
    [{["V:", Bits, "/little-", Sign, ", R1/binary"], "", "V"}];
%% 浮点：NaN / 无穷大匹配不上 float 段，落到通用子句
fast(#{kind := scalar, type := T}, _Msg, _M) when T =:= float; T =:= double ->
    Bits = case T of float -> "32"; double -> "64" end,
    [{["V:", Bits, "/float-little, R1/binary"], "", "V"}];
fast(_F, _Msg, _M) ->
    [].

%% 长度前缀 1 或 2 字节的 length-delimited 值
len_pat(1, V) -> ["0:1, L:7, ", V, ":L/binary, R1/binary"];
len_pat(2, V) -> ["1:1, L0:7, 0:1, L1:7, ", V, ":((L1 bsl 7) bor L0)/binary, R1/binary"].

%% 非负且小于 2^7 的 varint：int32 / int64 / uint* 不用转换
small_conv(T, V) when T =:= int32; T =:= int64; T =:= uint32; T =:= uint64 -> V;
small_conv(T, V) when T =:= sint32; T =:= sint64 -> ["((", V, " bsr 1) bxor -(", V, " band 1))"];
small_conv(bool, V) -> ["(", V, " =/= 0)"].

%% 读到值之后的子句体（以 " -> " 开头）
one(F, Stmts, V, #{id := Id} = Msg, M) ->
    Body = case F of
               #{kind := enum, enum := E} ->
                   case closed(E, M) of
                       true -> fmt("case ~ts of _ when is_integer(~ts) -> ~ts; _ -> ~ts end",
                                   [V, V, unk_raw(Msg, M), store(F, V, M)]);
                       false -> store(F, V, M)
                   end;
               _ -> store(F, V, M)
           end,
    [" -> ", Stmts, fmt("d_~b(R1, ~ts, D, O, End)", [Id, Body])].

%% 未知字段：整个字段（Bin 开头到 R1）
unk_raw(Msg, M) ->
    case maps:get(preserve_unknown, M) andalso not maps:get(synthetic, Msg) of
        true -> "'$unk'('$raw'(Bin, R1), A, O)";
        false -> "A"
    end.

key(N, W) -> (N bsl 3) bor W.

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
    I = maps:get(N, Ids),
    fmt("d_~b(~ts, i_~b(), ~ts, O, ~ts)", [I, Bin, I, D, End]);
sub(#{msg := {Mod, N}}, Bin, D, End, _M) ->
    fmt("~ts:'$decode'(~ts, ~ts, ~ts, O, ~ts)", [q(Mod), Bin, q(N), D, End]).

merge(#{msg := {local, N}}, Old, New, #{msg_ids := Ids}) ->
    fmt("m_~b(~ts, ~ts)", [maps:get(N, Ids), Old, New]);
merge(#{msg := {Mod, N}}, Old, New, _M) ->
    fmt("~ts:'$merge'(~ts, ~ts, ~ts)", [q(Mod), Old, New, q(N)]).

%% 把值存进累加器 A 的表达式
store(#{repeated := true, name := FN}, V, _M) ->
    fmt("A#{~ts := [~ts | map_get(~ts, A)]}", [q(FN), V, q(FN)]);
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
store(#{name := FN} = F, V, _M) ->
    case preset(F) of
        true -> fmt("A#{~ts := ~ts}", [q(FN), V]);
        false -> fmt("A#{~ts => ~ts}", [q(FN), V])
    end.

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
    KW = wire_type(K),
    VW = case V of #{kind := group} -> 3; _ -> wire_type(V) end,
    Heads = [entry_head(F, key(1, KW), Tail, [" -> ", S, fmt("~ts(R1, ~ts, MV, D, O)", [F, X])])
             || {Tail, S, X} <- fast(K, Msg, M) ++ [{"R/binary", KS, KV}]]
        ++ [entry_head(F, key(2, VW), Tail, [" -> ", S, fmt("~ts(R1, MK, ~ts, D, O)", [F, X])])
            || {Tail, S, X} <- fast(V, Msg, M) ++ [{"R/binary", VS, VV}]],
    [fmt("~ts(B, D, O) -> ~ts(B, ~ts, ~ts, D, O).\n", [F, F, entry_zero(K, M), VDefault]),
     Fin,
     fmt("~ts(<<>>, MK, MV, _D, _O) -> {MK, MV};\n", [F]),
     Heads,
     fmt("~ts(Bin, MK, MV, D, O) ->\n    case '$dtag'(Bin) of\n", [F]),
     "        ", ckey(1, wire_type(K)), " -> ", KS, fmt("~ts(R1, ~ts, MV, D, O);\n", [F, KV]),
     "        ", ckey(2, case V of #{kind := group} -> 3; _ -> wire_type(V) end), " -> ", VS,
     fmt("~ts(R1, MK, ~ts, D, O);\n", [F, VV]),
     fmt("        {Key, R} -> R1 = '$skip'(Key, R, D, ~ts), ~ts(R1, MK, MV, D, O)\n", [q(Name), F]),
     "    end.\n"].

ckey(N, W) -> ["{", integer_to_list(key(N, W)), ", R}"].

%% map entry 的函数头子句（tag 规范编码时直接匹配；没用到的参数加下划线）
entry_head(F, Key, Tail, Rest) ->
    Body = unicode:characters_to_binary(Rest),
    Arg = fun(V) -> case re:run(Body, ["\\b", V, "\\b"], [{capture, none}]) of
                        match -> V;
                        nomatch -> ["_", V]
                    end
          end,
    Tag = join(", ", [integer_to_list(B) || <<B>> <= bpb_wire:encode_varint(Key)]),
    [fmt("~ts(<<~ts, ~ts>>, ~ts, ~ts, ~ts, ~ts)", [F, Tag, Tail, Arg("MK"), Arg("MV"), Arg("D"), Arg("O")]),
     Rest, ";\n"].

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
    Store = fmt("A#{~ts := [V | map_get(~ts, A)]}", [q(FN), q(FN)]),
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
    Req = [q(FN) || #{required := true, name := FN} <- Fs],
    {Steps, Last0} =
        case Lists of
            [] -> {[], "A0"};
            _ -> {[["A1 = A0#{", join(", ", [fmt("~ts := '$rev'(map_get(~ts, A0))", [q(FN), q(FN)])
                                               || FN <- Lists]), "}"]],
                  "A1"}
        end,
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
    [fmt("f_~b(A0, ~ts) ->\n    ", [Id, OArg]), join(",\n    ", Steps ++ [Last]), ".\n"].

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
