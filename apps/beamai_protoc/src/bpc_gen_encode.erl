-module(bpc_gen_encode).
-moduledoc """
生成编码函数（designs/protoc.md §8.4）。

- 每个消息一个 `e_<Id>(Msg, Opts)`，按字段号升序输出 iolist（与 C++ 相同：oneof 成员
  在各自的字段号位置，扩展在各扩展范围的位置，未知字段在最后）；
- 显式存在性：map 里有键才写；隐式存在性：不等于零值才写（`-0.0` 要写）；
- packed 先编成一段再加长度前缀（标量类型在一个二进制上追加，`'$pk_<类型>'`）；DELIMITED（group）是 START_GROUP + 内容 + END_GROUP；
- map 字段每个条目都写 key 和 value；`deterministic` 选项下按 key 排序；
- required 字段缺失时报 `missing_required`。
""".

-export([functions/1, tag/2, wire_type/1, enum_fun/2, msg_call/4, zero/2, value_type/1]).

-import(bpc_gen_erl, [q/1, s/1, fmt/2, join/2]).

-doc "编码相关的全部函数文本。".
-spec functions(bpc_gen_erl:model()) -> iodata().
functions(#{messages := Msgs, ext_msgs := XMsgs, enum_refs := Refs} = M) ->
    Real = [Msg || #{map_entry := false} = Msg <- Msgs],
    [api(Real, M),
     [message(Msg, M) || Msg <- Real ++ XMsgs],
     ext_api(XMsgs),
     [enum_encoder(E) || E <- maps:values(Refs)]].

api(Real, M) ->
    Specs = case Real of
                [] -> [];
                _ -> ["-spec encode_msg(", value_type(M), ", atom()) -> iodata().\n",
                      "-spec encode_msg(", value_type(M), ", atom(), list() | map()) -> iodata().\n"]
            end,
    [Specs,
     "encode_msg(Msg, Name) -> encode_msg(Msg, Name, []).\n",
     encode_boundary(M), ".\n",
     "-doc false.\n-spec '$encode'(map(), atom(), map()) -> iodata().\n",
     [fmt("'$encode'(Msg, ~ts, O) -> e_~b(Msg, O);\n", [q(N), I])
      || #{name := N, id := I} <- Real],
     "'$encode'(_Msg, Name, _O) -> erlang:error({protobuf_encode, unknown_message, #{message => Name}}).\n"].

encode_boundary(#{msg_format := F}) when F =:= records; F =:= native_records ->
    "encode_msg(Msg, Name, Opts) -> '$encode'('$to_map'(Msg, Name), Name, '$eopts'(Opts))";
encode_boundary(_M) ->
    "encode_msg(Msg, Name, Opts) -> '$encode'(Msg, Name, '$eopts'(Opts))".

ext_api([]) -> [];
ext_api(XMsgs) ->
    ["-doc false.\n",
     [fmt("'$encode_ext'(~ts, V, O) -> e_~b(#{~ts => V}, O);\n", [q(N), I, q(N)])
      || #{name := N, id := I} <- XMsgs],
     "'$encode_ext'(Name, _V, _O) -> erlang:error({protobuf_encode, unknown_extension, #{extension => Name}}).\n"].

%%--------------------------------------------------------------------

message(#{id := Id, name := Name, fields := Fs, ext_ranges := Ranges} = Msg, M) ->
    Items = lists:keysort(1, [{N, {field, F}} || #{number := N} = F <- Fs]
                          ++ [{S, {ext, S, E}} || {S, E} <- Ranges]),
    Parts = [part(Item, Msg, M) || {_, Item} <- Items]
        ++ case maps:get(synthetic, Msg, false) of
               true -> [];
               false -> ["case Msg of #{'$unknown' := U} -> U; #{} -> [] end"]
           end,
    Args = case lists:any(fun uses_opts/1, Fs) orelse Ranges =/= [] of
               true -> "Msg, O";
               false -> "Msg, _O"
           end,
    [fmt("e_~b(~ts) when is_map(Msg) ->\n    [", [Id, Args]), join(",\n     ", Parts), "];\n",
     fmt("e_~b(Msg, _O) -> erlang:error({protobuf_encode, not_a_map, #{message => ~ts, value => Msg}}).\n",
         [Id, q(Name)])].

uses_opts(#{kind := K}) -> K =:= message orelse K =:= group orelse K =:= map;
uses_opts(_) -> false.

part({ext, S, E}, #{name := Name}, _M) ->
    fmt("'$ext'(Msg, ~ts, ~b, ~b, O)", [q(Name), S, E]);
part({field, #{oneof := O} = F}, Msg, M) when O =/= none ->
    case maps:get(oneof_mode, M) of
        tagged ->
            V = var(F),
            fmt("case Msg of #{~ts := {~ts, ~ts}} -> ~ts; #{} -> [] end",
                [q(O), q(maps:get(name, F)), V, emit(F, V, M)]);
        flat -> plain(F, Msg, M)
    end;
part({field, F}, Msg, M) ->
    plain(F, Msg, M).

plain(#{name := FN, kind := map} = F, _Msg, M) ->
    V = var(F),
    E = ["E", s(maps:get(number, F))],
    fmt("case Msg of #{~ts := ~ts} when map_size(~ts) > 0 -> [~ts || ~ts <- '$ml'(~ts, O)]; #{} -> [] end",
        [q(FN), V, V, map_entry(F, E, M), E, V]);
plain(#{name := FN, repeated := true, packed := true} = F, _Msg, M) ->
    V = var(F),
    X = ["X", s(maps:get(number, F))],
    case F of
        #{kind := scalar, type := T} ->
            fmt("case Msg of #{~ts := [_ | _] = ~ts} -> [~ts, '$len'('$pk_~ts'(~ts, <<>>))]; #{} -> [] end",
                [q(FN), V, tag(maps:get(number, F), 2), T, V]);
        _ ->
            fmt("case Msg of #{~ts := [_ | _] = ~ts} -> [~ts, '$sub'([~ts || ~ts <- ~ts])]; #{} -> [] end",
                [q(FN), V, tag(maps:get(number, F), 2), value(F, X, M), X, V])
    end;
plain(#{name := FN, repeated := true} = F, _Msg, M) ->
    V = var(F),
    X = ["X", s(maps:get(number, F))],
    fmt("case Msg of #{~ts := [_ | _] = ~ts} -> [~ts || ~ts <- ~ts]; #{} -> [] end",
        [q(FN), V, emit(F, X, M), X, V]);
plain(#{name := FN, presence := implicit} = F, _Msg, M) ->
    V = var(F),
    Guards = [[V, " =/= ", Z] || Z <- zero_guards(F, M)],
    fmt("case Msg of #{~ts := ~ts} when ~ts -> ~ts; #{} -> [] end",
        [q(FN), V, join(", ", Guards), emit(F, V, M)]);
plain(#{name := FN, required := true} = F, #{name := MsgName}, M) ->
    V = var(F),
    fmt("case Msg of #{~ts := ~ts} -> ~ts; #{} -> '$missing'(~ts, ~ts) end",
        [q(FN), V, emit(F, V, M), q(MsgName), q(FN)]);
plain(#{name := FN} = F, _Msg, M) ->
    V = var(F),
    fmt("case Msg of #{~ts := ~ts} -> ~ts; #{} -> [] end", [q(FN), V, emit(F, V, M)]).

var(#{number := N}) -> ["V", s(N)].

%% 一个值连同 tag
emit(#{kind := group, number := N} = F, V, M) ->
    ["[", tag(N, 3), ", ", msg_call(F, V, "O", M), ", ", tag(N, 4), "]"];
emit(#{number := N} = F, V, M) ->
    ["[", tag(N, wire_type(F)), ", ", value(F, V, M), "]"].

map_entry(#{number := N, key := K, value := Val}, E, M) ->
    KV = [E, "K"], VV = [E, "V"],
    ["begin {", KV, ", ", VV, "} = ", E, ", [", tag(N, 2), ", '$sub'([", emit(K, KV, M), ", ",
     emit(Val, VV, M), "])] end"].

-doc "值（不带 tag）的编码表达式。".
value(#{kind := enum, enum := E}, V, M) ->
    ["'$ev'(", enum_fun(E, M), "(", V, "))"];
value(#{kind := message} = F, V, M) ->
    ["'$sub'(", msg_call(F, V, "O", M), ")"];
value(#{kind := scalar, type := T}, V, _M) ->
    scalar(T, V).

scalar(T, V) when T =:= int32; T =:= int64 -> ["'$ev'(", V, ")"];
scalar(T, V) when T =:= uint32; T =:= uint64 -> ["'$v'(", V, ")"];
scalar(sint32, V) -> ["'$zz32'(", V, ")"];
scalar(sint64, V) -> ["'$zz64'(", V, ")"];
scalar(bool, V) -> ["'$bool'(", V, ")"];
scalar(fixed32, V) -> ["<<", V, ":32/little>>"];
scalar(sfixed32, V) -> ["<<", V, ":32/little-signed>>"];
scalar(fixed64, V) -> ["<<", V, ":64/little>>"];
scalar(sfixed64, V) -> ["<<", V, ":64/little-signed>>"];
scalar(float, V) -> ["'$f32'(", V, ")"];
scalar(double, V) -> ["'$f64'(", V, ")"];
scalar(T, V) when T =:= string; T =:= bytes -> ["'$len'(", V, ")"].

-doc "调用子消息的编码（本模块或别的模块）。".
-spec msg_call(bpc_gen_erl:field(), iodata(), iodata(), bpc_gen_erl:model()) -> iodata().
msg_call(#{msg := {local, N}}, V, O, #{msg_ids := Ids}) ->
    fmt("e_~b(~ts, ~ts)", [maps:get(N, Ids), V, O]);
msg_call(#{msg := {Mod, N}}, V, O, _M) ->
    fmt("~ts:'$encode'(~ts, ~ts, ~ts)", [q(Mod), V, q(N), O]).

-doc "枚举（原子 → 整数）转换函数名。".
-spec enum_fun(binary(), bpc_gen_erl:model()) -> iodata().
enum_fun(E, #{enum_refs := Refs}) ->
    ["ee_", s(maps:get(id, maps:get(E, Refs)))].

enum_encoder(#{id := Id, name := Name, values := Vs}) ->
    Seen = lists:ukeysort(1, Vs),
    Ordered = [{A, V} || {A, V} <- Vs, lists:member({A, V}, Seen)],
    [[fmt("ee_~b(~ts) -> ~b;\n", [Id, q(A), V]) || {A, V} <- dedup(Ordered)],
     fmt("ee_~b(V) when is_integer(V), V >= -2147483648, V =< 2147483647 -> V;\n", [Id]),
     fmt("ee_~b(V) -> erlang:error({protobuf_encode, {bad_enum, ~ts, V}, #{}}).\n", [Id, q(Name)])].

dedup(L) -> dedup(L, []).
dedup([], _) -> [];
dedup([{A, _} = X | R], Seen) ->
    case lists:member(A, Seen) of
        true -> dedup(R, Seen);
        false -> [X | dedup(R, [A | Seen])]
    end.

-doc "隐式存在性字段的零值（文本，可以有多个：整数 0 与浮点 0.0 等）。".
-spec zero(bpc_gen_erl:field(), bpc_gen_erl:model()) -> iodata().
zero(#{kind := enum, enum := E}, #{enum_refs := Refs}) ->
    #{values := Vs} = maps:get(E, Refs),
    case [A || {A, 0} <- Vs] of
        [A | _] -> q(A);
        [] -> q(element(1, hd(Vs)))
    end;
zero(#{kind := scalar, type := T}, _M) ->
    case T of
        _ when T =:= float; T =:= double -> "+0.0";
        bool -> "false";
        _ when T =:= string; T =:= bytes -> "<<>>";
        _ -> "0"
    end.

zero_guards(#{kind := enum} = F, M) -> [zero(F, M), "0"];
zero_guards(#{kind := scalar, type := T} = F, M) when T =:= float; T =:= double ->
    [zero(F, M), "0"];
zero_guards(F, M) -> [zero(F, M)].

-doc "字段的 wire type 编号。".
-spec wire_type(bpc_gen_erl:field()) -> 0..5.
wire_type(#{kind := enum}) -> 0;
wire_type(#{kind := message}) -> 2;
wire_type(#{kind := map}) -> 2;
wire_type(#{kind := group}) -> 3;
wire_type(#{kind := scalar, type := T}) ->
    case T of
        _ when T =:= fixed64; T =:= sfixed64; T =:= double -> 1;
        _ when T =:= fixed32; T =:= sfixed32; T =:= float -> 5;
        _ when T =:= string; T =:= bytes -> 2;
        _ -> 0
    end.

-doc "tag 的二进制字面量文本。".
-spec tag(pos_integer(), 0..5) -> iodata().
tag(N, W) ->
    Bytes = binary_to_list(bpb_wire:encode_varint((N bsl 3) bor W)),
    ["<<", join(",", [integer_to_list(B) || B <- Bytes]), ">>"].

-doc "对外 API 的值类型：maps 格式写 `map()`；records 格式的值是 record，写 `term()`。".
-spec value_type(bpc_gen_erl:model()) -> string().
value_type(M) ->
    case maps:get(msg_format, M, maps) of
        maps -> "map()";
        _ -> "term()"
    end.
