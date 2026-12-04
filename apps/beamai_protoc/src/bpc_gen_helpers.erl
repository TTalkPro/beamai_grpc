-module(bpc_gen_helpers).
-moduledoc """
生成模块里内联的小帮助函数（varint、zigzag、标量编解码、packed 循环等）。

热路径不调用运行时模块（designs/protoc.md §8.4），所以这些函数每个生成模块各带一份；
只输出生成代码里实际引用到的那些（xref 的 `locals_not_used` 不会报）。
""".

-export([select/1, inline/1]).

-doc "按生成代码文本里出现的名字，选出要附带的帮助函数（含它们互相引用的）。".
-spec select(iodata()) -> iodata().
select(Text) ->
    Bin = unicode:characters_to_binary(Text),
    Used = closure([N || {N, _} <- defs(), uses(Bin, N)], []),
    [Src || {N, Src} <- defs(), lists:member(N, Used)].

closure([], Acc) -> Acc;
closure([N | Rest], Acc) ->
    case lists:member(N, Acc) of
        true -> closure(Rest, Acc);
        false ->
            Src = iolist_to_binary(proplists:get_value(N, defs())),
            More = [M || {M, _} <- defs(), M =/= N, uses(Src, M)],
            closure(More ++ Rest, [N | Acc])
    end.

%% 同名不同元数的（`$dv/3`）按名字部分匹配
uses(Bin, Name) ->
    [Base | _] = binary:split(Name, <<"/">>),
    binary:match(Bin, <<"'", Base/binary, "'(">>) =/= nomatch.

-doc "选中的帮助函数里，小到值得让编译器内联的那些（`-compile({inline, ...})` 用）。".
-spec inline(iodata()) -> [string()].
inline(Text) ->
    Bin = unicode:characters_to_binary(Text),
    Used = closure([N || {N, _} <- defs(), uses(Bin, N)], []),
    [F || {N, F} <- [{<<"$depth">>, "'$depth'/2"}, {<<"$fin_unk">>, "'$fin_unk'/1"}, {<<"$rev">>, "'$rev'/1"}],
          lists:member(N, Used)].

defs() ->
    [%% ---- 编码 ----
     {<<"$v">>, <<"
'$v'(N) when N < 16#80 -> <<N>>;
'$v'(N) when N < 16#4000 -> <<1:1, N:7, (N bsr 7)>>;
'$v'(N) when N < 16#200000 -> <<1:1, N:7, 1:1, (N bsr 7):7, (N bsr 14)>>;
'$v'(N) when N < 16#10000000 -> <<1:1, N:7, 1:1, (N bsr 7):7, 1:1, (N bsr 14):7, (N bsr 21)>>;
'$v'(N) -> <<1:1, N:7, 1:1, (N bsr 7):7, 1:1, (N bsr 14):7, 1:1, (N bsr 21):7, ('$v'(N bsr 28))/binary>>.
">>},
     {<<"$ev">>, <<"
'$ev'(N) when is_integer(N), N >= 0 -> '$v'(N);
'$ev'(N) when is_integer(N) -> '$v'(N + 18446744073709551616).
">>},
     {<<"$zz32">>, <<"
'$zz32'(N) when is_integer(N), N >= 0 -> '$v'(N bsl 1);
'$zz32'(N) when is_integer(N) -> '$v'(((-N) bsl 1) - 1).
">>},
     {<<"$zz64">>, <<"
'$zz64'(N) when is_integer(N), N >= 0 -> '$v'(N bsl 1);
'$zz64'(N) when is_integer(N) -> '$v'(((-N) bsl 1) - 1).
">>},
     {<<"$bool">>, <<"
'$bool'(true) -> <<1>>;
'$bool'(false) -> <<0>>.
">>},
     {<<"$f32">>, <<"
'$f32'(V) when is_float(V) ->
    try <<V:32/float-little>> catch error:badarg -> bpb_wire:encode_float(V) end;
'$f32'(V) -> bpb_wire:encode_float(V).
">>},
     {<<"$f64">>, <<"
'$f64'(V) when is_float(V) -> <<V:64/float-little>>;
'$f64'(V) -> bpb_wire:encode_double(V).
">>},
     {<<"$len">>, <<"
'$len'(B) when is_binary(B) -> ['$v'(byte_size(B)), B].
">>},
     {<<"$sub">>, <<"
'$sub'(Io) -> ['$v'(iolist_size(Io)), Io].
">>},
     {<<"$pk_int32">>, <<"
'$pk_int32'([X | T], B) -> '$pk_int32'(T, <<B/binary, ('$ev'(X))/binary>>);
'$pk_int32'([], B) -> B.
">>},
     {<<"$pk_int64">>, <<"
'$pk_int64'([X | T], B) -> '$pk_int64'(T, <<B/binary, ('$ev'(X))/binary>>);
'$pk_int64'([], B) -> B.
">>},
     {<<"$pk_uint32">>, <<"
'$pk_uint32'([X | T], B) -> '$pk_uint32'(T, <<B/binary, ('$v'(X))/binary>>);
'$pk_uint32'([], B) -> B.
">>},
     {<<"$pk_uint64">>, <<"
'$pk_uint64'([X | T], B) -> '$pk_uint64'(T, <<B/binary, ('$v'(X))/binary>>);
'$pk_uint64'([], B) -> B.
">>},
     {<<"$pk_sint32">>, <<"
'$pk_sint32'([X | T], B) -> '$pk_sint32'(T, <<B/binary, ('$zz32'(X))/binary>>);
'$pk_sint32'([], B) -> B.
">>},
     {<<"$pk_sint64">>, <<"
'$pk_sint64'([X | T], B) -> '$pk_sint64'(T, <<B/binary, ('$zz64'(X))/binary>>);
'$pk_sint64'([], B) -> B.
">>},
     {<<"$pk_bool">>, <<"
'$pk_bool'([X | T], B) -> '$pk_bool'(T, <<B/binary, ('$bool'(X))/binary>>);
'$pk_bool'([], B) -> B.
">>},
     {<<"$pk_float">>, <<"
'$pk_float'([X | T], B) -> '$pk_float'(T, <<B/binary, ('$f32'(X))/binary>>);
'$pk_float'([], B) -> B.
">>},
     {<<"$pk_double">>, <<"
'$pk_double'([X | T], B) -> '$pk_double'(T, <<B/binary, ('$f64'(X))/binary>>);
'$pk_double'([], B) -> B.
">>},
     {<<"$pk_fixed32">>, <<"
'$pk_fixed32'([X | T], B) -> '$pk_fixed32'(T, <<B/binary, X:32/little>>);
'$pk_fixed32'([], B) -> B.
">>},
     {<<"$pk_sfixed32">>, <<"
'$pk_sfixed32'([X | T], B) -> '$pk_sfixed32'(T, <<B/binary, X:32/little-signed>>);
'$pk_sfixed32'([], B) -> B.
">>},
     {<<"$pk_fixed64">>, <<"
'$pk_fixed64'([X | T], B) -> '$pk_fixed64'(T, <<B/binary, X:64/little>>);
'$pk_fixed64'([], B) -> B.
">>},
     {<<"$pk_sfixed64">>, <<"
'$pk_sfixed64'([X | T], B) -> '$pk_sfixed64'(T, <<B/binary, X:64/little-signed>>);
'$pk_sfixed64'([], B) -> B.
">>},
     {<<"$ml">>, <<"
'$ml'(Map, #{deterministic := true}) -> lists:sort(maps:to_list(Map));
'$ml'(Map, _) -> maps:to_list(Map).
">>},
     {<<"$missing">>, <<"
'$missing'(Msg, Field) ->
    erlang:error({protobuf_encode, missing_required, #{message => Msg, field => Field}}).
">>},
     {<<"$eopts">>, <<"
'$eopts'(Opts) when is_map(Opts) -> Opts;
'$eopts'(Opts) when is_list(Opts) ->
    #{deterministic => proplists:get_bool(deterministic, Opts)}.
">>},
     {<<"$ext">>, <<"
'$ext'(#{'$extensions' := X}, Msg, S, E, O) ->
    [bpb_ext:encode(Msg, N, V, O) || {N, V} <- lists:sort(maps:to_list(X)), N >= S, N < E];
'$ext'(_, _Msg, _S, _E, _O) -> [].
">>},
     %% ---- 解码 ----
     {<<"$dv">>, <<"
'$dv'(<<0:1, X:7, R/binary>>) -> {X, R};
'$dv'(<<1:1, X0:7, 0:1, X1:7, R/binary>>) -> {X0 bor (X1 bsl 7), R};
'$dv'(<<1:1, X0:7, 1:1, X1:7, 0:1, X2:7, R/binary>>) -> {X0 bor (X1 bsl 7) bor (X2 bsl 14), R};
'$dv'(<<1:1, X0:7, 1:1, X1:7, 1:1, X2:7, 0:1, X3:7, R/binary>>) -> {X0 bor (X1 bsl 7) bor (X2 bsl 14) bor (X3 bsl 21), R};
'$dv'(<<1:1, X0:7, 1:1, X1:7, 1:1, X2:7, 1:1, X3:7, 0:1, X4:7, R/binary>>) -> {X0 bor (X1 bsl 7) bor (X2 bsl 14) bor (X3 bsl 21) bor (X4 bsl 28), R};
'$dv'(<<1:1, X0:7, 1:1, X1:7, 1:1, X2:7, 1:1, X3:7, 1:1, X4:7, 0:1, X5:7, R/binary>>) -> {X0 bor (X1 bsl 7) bor (X2 bsl 14) bor (X3 bsl 21) bor (X4 bsl 28) bor (X5 bsl 35), R};
'$dv'(<<1:1, X0:7, 1:1, X1:7, 1:1, X2:7, 1:1, X3:7, 1:1, X4:7, 1:1, X5:7, 0:1, X6:7, R/binary>>) -> {X0 bor (X1 bsl 7) bor (X2 bsl 14) bor (X3 bsl 21) bor (X4 bsl 28) bor (X5 bsl 35) bor (X6 bsl 42), R};
'$dv'(<<1:1, X0:7, 1:1, X1:7, 1:1, X2:7, 1:1, X3:7, 1:1, X4:7, 1:1, X5:7, 1:1, X6:7, 0:1, X7:7, R/binary>>) -> {X0 bor (X1 bsl 7) bor (X2 bsl 14) bor (X3 bsl 21) bor (X4 bsl 28) bor (X5 bsl 35) bor (X6 bsl 42) bor (X7 bsl 49), R};
'$dv'(<<1:1, X0:7, 1:1, X1:7, 1:1, X2:7, 1:1, X3:7, 1:1, X4:7, 1:1, X5:7, 1:1, X6:7, 1:1, X7:7, 0:1, X8:7, R/binary>>) -> {X0 bor (X1 bsl 7) bor (X2 bsl 14) bor (X3 bsl 21) bor (X4 bsl 28) bor (X5 bsl 35) bor (X6 bsl 42) bor (X7 bsl 49) bor (X8 bsl 56), R};
'$dv'(<<1:1, X0:7, 1:1, X1:7, 1:1, X2:7, 1:1, X3:7, 1:1, X4:7, 1:1, X5:7, 1:1, X6:7, 1:1, X7:7, 1:1, X8:7, 0:1, X9:7, R/binary>>) -> {(X0 bor (X1 bsl 7) bor (X2 bsl 14) bor (X3 bsl 21) bor (X4 bsl 28) bor (X5 bsl 35) bor (X6 bsl 42) bor (X7 bsl 49) bor (X8 bsl 56) bor (X9 bsl 63)) band 18446744073709551615, R};
'$dv'(B) -> '$dv'(B, 0, 0).
">>},
     {<<"$dtag">>, <<"
'$dtag'(<<0:1, X:7, R/binary>>) -> {X, R};
'$dtag'(B) ->
    case '$dv'(B) of
        {K, R} when byte_size(B) - byte_size(R) =< 5, K bsr 3 =< 536870911 -> {K, R};
        _ -> erlang:error({protobuf_decode, invalid_field_number, #{}})
    end.
">>},
     {<<"$dv/3">>, <<"
'$dv'(<<1:1, X:7, R/binary>>, S, Acc) when S < 63 -> '$dv'(R, S + 7, Acc bor (X bsl S));
'$dv'(<<0:1, X:7, R/binary>>, S, Acc) when S < 70 -> {(Acc bor (X bsl S)) band 18446744073709551615, R};
'$dv'(<<>>, _, _) -> erlang:error({protobuf_decode, truncated, #{what => varint}});
'$dv'(_, _, _) -> erlang:error({protobuf_decode, varint_too_long, #{}}).
">>},
     {<<"$i32">>, <<"
'$i32'(V) when V < 16#80000000 -> V;
'$i32'(V) -> case V band 16#FFFFFFFF of W when W < 16#80000000 -> W; W -> W - 16#100000000 end.
">>},
     {<<"$i64">>, <<"
'$i64'(V) when V < 16#8000000000000000 -> V;
'$i64'(V) -> V - 16#10000000000000000.
">>},
     {<<"$u32">>, <<"
'$u32'(V) -> V band 16#FFFFFFFF.
">>},
     {<<"$dzz32">>, <<"
'$dzz32'(V) -> W = V band 16#FFFFFFFF, (W bsr 1) bxor -(W band 1).
">>},
     {<<"$dzz64">>, <<"
'$dzz64'(V) -> (V bsr 1) bxor -(V band 1).
">>},
     {<<"$dlen">>, <<"
'$dlen'(B) ->
    {L, R} = '$dv'(B),
    case R of
        <<V:L/binary, R2/binary>> -> {V, R2};
        _ -> erlang:error({protobuf_decode, truncated, #{what => len, need => L}})
    end.
">>},
     {<<"$df32">>, <<"
'$df32'(<<V:32/float-little, R/binary>>) -> {V, R};
'$df32'(B) -> bpb_wire:decode_float(B).
">>},
     {<<"$df64">>, <<"
'$df64'(<<V:64/float-little, R/binary>>) -> {V, R};
'$df64'(B) -> bpb_wire:decode_double(B).
">>},
     {<<"$fx32">>, <<"
'$fx32'(<<V:32/little, R/binary>>) -> {V, R};
'$fx32'(_) -> erlang:error({protobuf_decode, truncated, #{what => fixed32}}).
">>},
     {<<"$sfx32">>, <<"
'$sfx32'(<<V:32/little-signed, R/binary>>) -> {V, R};
'$sfx32'(_) -> erlang:error({protobuf_decode, truncated, #{what => fixed32}}).
">>},
     {<<"$fx64">>, <<"
'$fx64'(<<V:64/little, R/binary>>) -> {V, R};
'$fx64'(_) -> erlang:error({protobuf_decode, truncated, #{what => fixed64}}).
">>},
     {<<"$sfx64">>, <<"
'$sfx64'(<<V:64/little-signed, R/binary>>) -> {V, R};
'$sfx64'(_) -> erlang:error({protobuf_decode, truncated, #{what => fixed64}}).
">>},
     {<<"$utf8">>, <<"
'$utf8'(B, Msg, Field) ->
    case unicode:characters_to_binary(B, utf8, utf8) of
        B -> B;
        _ -> erlang:error({protobuf_decode, invalid_utf8, #{message => Msg, field => Field}})
    end.
">>},
     {<<"$skip">>, <<"
'$skip'(Key, Bin, D, Msg) ->
    case Key bsr 3 of
        0 -> erlang:error({protobuf_decode, invalid_field_number, #{message => Msg}});
        F ->
            case Key band 7 of
                W when W > 5 -> erlang:error({protobuf_decode, invalid_wire_type, #{message => Msg, field => F, wire_type => W}});
                4 -> erlang:error({protobuf_decode, unexpected_end_group, #{message => Msg, field => F}});
                W -> bpb_wire:skip_field(bpb_wire:wire_type(W), F, Bin, D)
            end
    end.
">>},
     {<<"$raw">>, <<"
'$raw'(Bin, Rest) -> binary:part(Bin, 0, byte_size(Bin) - byte_size(Rest)).
">>},
     {<<"$unk">>, <<"
'$unk'(Raw, #{'$unknown' := U} = A, #{discard_unknown := false}) -> A#{'$unknown' := [Raw | U]};
'$unk'(Raw, A, #{discard_unknown := false}) -> A#{'$unknown' => [Raw]};
'$unk'(_Raw, A, _O) -> A.
">>},
     {<<"$xunk">>, <<"
'$xunk'(N, Raw, #{'$extensions' := X} = A) ->
    case X of
        #{N := {raw, L}} -> A#{'$extensions' := X#{N := {raw, [Raw | L]}}};
        #{} -> A#{'$extensions' := X#{N => {raw, [Raw]}}}
    end;
'$xunk'(N, Raw, A) -> A#{'$extensions' => #{N => {raw, [Raw]}}}.
">>},
     {<<"$fin_unk">>, <<"
'$fin_unk'(#{'$unknown' := U} = A) -> A#{'$unknown' := iolist_to_binary(lists:reverse(U))};
'$fin_unk'(A) -> A.
">>},
     {<<"$fin_ext">>, <<"
'$fin_ext'(#{'$extensions' := X} = A) ->
    A#{'$extensions' := maps:map(fun(_, {raw, L}) -> {raw, iolist_to_binary(lists:reverse(L))}; (_, V) -> V end, X)};
'$fin_ext'(A) -> A.
">>},
     {<<"$rev">>, <<"
'$rev'([]) -> [];
'$rev'([_] = L) -> L;
'$rev'(L) -> lists:reverse(L).
">>},
     {<<"$depth">>, <<"
'$depth'(0, Msg) -> erlang:error({protobuf_decode, max_depth, #{message => Msg}});
'$depth'(D, _Msg) -> D - 1.
">>},
     {<<"$dopts">>, <<"
'$dopts'(Opts) when is_list(Opts) -> '$dopts'(maps:from_list([case O of {K, V} -> {K, V}; K -> {K, true} end || O <- Opts]));
'$dopts'(Opts) when is_map(Opts) ->
    #{max_depth => maps:get(max_depth, Opts, 100),
      discard_unknown => maps:get(discard_unknown, Opts, false),
      check_required => maps:get(check_required, Opts, true)}.
">>},
     {<<"$req">>, <<"
'$req'(A, Fields, Msg, #{check_required := true}) ->
    case [F || F <- Fields, not is_map_key(F, A)] of
        [] -> A;
        Missing -> erlang:error({protobuf_decode, missing_required, #{message => Msg, fields => Missing}})
    end;
'$req'(A, _Fields, _Msg, _O) -> A.
">>},
     {<<"$dp_int32">>, <<"
'$dp_int32'(<<>>, Acc) -> Acc;
'$dp_int32'(<<0:1, X:7, R/binary>>, Acc) -> '$dp_int32'(R, [X | Acc]);
'$dp_int32'(<<1:1, X0:7, 0:1, X1:7, R/binary>>, Acc) -> X = (X1 bsl 7) bor X0, '$dp_int32'(R, [X | Acc]);
'$dp_int32'(B, Acc) -> {V, R} = '$dv'(B), '$dp_int32'(R, ['$i32'(V) | Acc]).
">>},
     {<<"$dp_int64">>, <<"
'$dp_int64'(<<>>, Acc) -> Acc;
'$dp_int64'(<<0:1, X:7, R/binary>>, Acc) -> '$dp_int64'(R, [X | Acc]);
'$dp_int64'(<<1:1, X0:7, 0:1, X1:7, R/binary>>, Acc) -> X = (X1 bsl 7) bor X0, '$dp_int64'(R, [X | Acc]);
'$dp_int64'(B, Acc) -> {V, R} = '$dv'(B), '$dp_int64'(R, ['$i64'(V) | Acc]).
">>},
     {<<"$dp_uint32">>, <<"
'$dp_uint32'(<<>>, Acc) -> Acc;
'$dp_uint32'(<<0:1, X:7, R/binary>>, Acc) -> '$dp_uint32'(R, [X | Acc]);
'$dp_uint32'(<<1:1, X0:7, 0:1, X1:7, R/binary>>, Acc) -> X = (X1 bsl 7) bor X0, '$dp_uint32'(R, [X | Acc]);
'$dp_uint32'(B, Acc) -> {V, R} = '$dv'(B), '$dp_uint32'(R, ['$u32'(V) | Acc]).
">>},
     {<<"$dp_uint64">>, <<"
'$dp_uint64'(<<>>, Acc) -> Acc;
'$dp_uint64'(<<0:1, X:7, R/binary>>, Acc) -> '$dp_uint64'(R, [X | Acc]);
'$dp_uint64'(<<1:1, X0:7, 0:1, X1:7, R/binary>>, Acc) -> X = (X1 bsl 7) bor X0, '$dp_uint64'(R, [X | Acc]);
'$dp_uint64'(B, Acc) -> {V, R} = '$dv'(B), '$dp_uint64'(R, [V | Acc]).
">>},
     {<<"$dp_sint32">>, <<"
'$dp_sint32'(<<>>, Acc) -> Acc;
'$dp_sint32'(<<0:1, X:7, R/binary>>, Acc) -> '$dp_sint32'(R, [(X bsr 1) bxor -(X band 1) | Acc]);
'$dp_sint32'(<<1:1, X0:7, 0:1, X1:7, R/binary>>, Acc) -> X = (X1 bsl 7) bor X0, '$dp_sint32'(R, [(X bsr 1) bxor -(X band 1) | Acc]);
'$dp_sint32'(B, Acc) -> {V, R} = '$dv'(B), '$dp_sint32'(R, ['$dzz32'(V) | Acc]).
">>},
     {<<"$dp_sint64">>, <<"
'$dp_sint64'(<<>>, Acc) -> Acc;
'$dp_sint64'(<<0:1, X:7, R/binary>>, Acc) -> '$dp_sint64'(R, [(X bsr 1) bxor -(X band 1) | Acc]);
'$dp_sint64'(<<1:1, X0:7, 0:1, X1:7, R/binary>>, Acc) -> X = (X1 bsl 7) bor X0, '$dp_sint64'(R, [(X bsr 1) bxor -(X band 1) | Acc]);
'$dp_sint64'(B, Acc) -> {V, R} = '$dv'(B), '$dp_sint64'(R, ['$dzz64'(V) | Acc]).
">>},
     {<<"$dp_bool">>, <<"
'$dp_bool'(<<>>, Acc) -> Acc;
'$dp_bool'(<<0:1, X:7, R/binary>>, Acc) -> '$dp_bool'(R, [X =/= 0 | Acc]);
'$dp_bool'(<<1:1, X0:7, 0:1, X1:7, R/binary>>, Acc) -> X = (X1 bsl 7) bor X0, '$dp_bool'(R, [X =/= 0 | Acc]);
'$dp_bool'(B, Acc) -> {V, R} = '$dv'(B), '$dp_bool'(R, [V =/= 0 | Acc]).
">>},
     {<<"$dp_varint">>, <<"
'$dp_varint'(<<>>, Acc) -> Acc;
'$dp_varint'(<<0:1, X:7, R/binary>>, Acc) -> '$dp_varint'(R, [X | Acc]);
'$dp_varint'(<<1:1, X0:7, 0:1, X1:7, R/binary>>, Acc) -> X = (X1 bsl 7) bor X0, '$dp_varint'(R, [X | Acc]);
'$dp_varint'(B, Acc) -> {V, R} = '$dv'(B), '$dp_varint'(R, [V | Acc]).
">>},
     {<<"$dp_fixed32">>, <<"
'$dp_fixed32'(<<>>, Acc) -> Acc;
'$dp_fixed32'(<<V:32/little, R/binary>>, Acc) -> '$dp_fixed32'(R, [V | Acc]);
'$dp_fixed32'(B, Acc) -> {V, R} = '$fx32'(B), '$dp_fixed32'(R, [V | Acc]).
">>},
     {<<"$dp_sfixed32">>, <<"
'$dp_sfixed32'(<<>>, Acc) -> Acc;
'$dp_sfixed32'(<<V:32/little-signed, R/binary>>, Acc) -> '$dp_sfixed32'(R, [V | Acc]);
'$dp_sfixed32'(B, Acc) -> {V, R} = '$sfx32'(B), '$dp_sfixed32'(R, [V | Acc]).
">>},
     {<<"$dp_fixed64">>, <<"
'$dp_fixed64'(<<>>, Acc) -> Acc;
'$dp_fixed64'(<<V:64/little, R/binary>>, Acc) -> '$dp_fixed64'(R, [V | Acc]);
'$dp_fixed64'(B, Acc) -> {V, R} = '$fx64'(B), '$dp_fixed64'(R, [V | Acc]).
">>},
     {<<"$dp_sfixed64">>, <<"
'$dp_sfixed64'(<<>>, Acc) -> Acc;
'$dp_sfixed64'(<<V:64/little-signed, R/binary>>, Acc) -> '$dp_sfixed64'(R, [V | Acc]);
'$dp_sfixed64'(B, Acc) -> {V, R} = '$sfx64'(B), '$dp_sfixed64'(R, [V | Acc]).
">>},
     {<<"$dp_float">>, <<"
'$dp_float'(<<>>, Acc) -> Acc;
'$dp_float'(<<V:32/float-little, R/binary>>, Acc) -> '$dp_float'(R, [V | Acc]);
'$dp_float'(B, Acc) -> {V, R} = '$df32'(B), '$dp_float'(R, [V | Acc]).
">>},
     {<<"$dp_double">>, <<"
'$dp_double'(<<>>, Acc) -> Acc;
'$dp_double'(<<V:64/float-little, R/binary>>, Acc) -> '$dp_double'(R, [V | Acc]);
'$dp_double'(B, Acc) -> {V, R} = '$df64'(B), '$dp_double'(R, [V | Acc]).
">>},
     {<<"$vok_int32">>, <<"
'$vok_int32'(V) -> is_integer(V) andalso V >= -2147483648 andalso V =< 2147483647.
">>},
     {<<"$vok_sint32">>, <<"
'$vok_sint32'(V) -> is_integer(V) andalso V >= -2147483648 andalso V =< 2147483647.
">>},
     {<<"$vok_sfixed32">>, <<"
'$vok_sfixed32'(V) -> is_integer(V) andalso V >= -2147483648 andalso V =< 2147483647.
">>},
     {<<"$vok_int64">>, <<"
'$vok_int64'(V) -> is_integer(V) andalso V >= -9223372036854775808 andalso V =< 9223372036854775807.
">>},
     {<<"$vok_sint64">>, <<"
'$vok_sint64'(V) -> is_integer(V) andalso V >= -9223372036854775808 andalso V =< 9223372036854775807.
">>},
     {<<"$vok_sfixed64">>, <<"
'$vok_sfixed64'(V) -> is_integer(V) andalso V >= -9223372036854775808 andalso V =< 9223372036854775807.
">>},
     {<<"$vok_uint32">>, <<"
'$vok_uint32'(V) -> is_integer(V) andalso V >= 0 andalso V =< 4294967295.
">>},
     {<<"$vok_fixed32">>, <<"
'$vok_fixed32'(V) -> is_integer(V) andalso V >= 0 andalso V =< 4294967295.
">>},
     {<<"$vok_uint64">>, <<"
'$vok_uint64'(V) -> is_integer(V) andalso V >= 0 andalso V =< 18446744073709551615.
">>},
     {<<"$vok_fixed64">>, <<"
'$vok_fixed64'(V) -> is_integer(V) andalso V >= 0 andalso V =< 18446744073709551615.
">>},
     {<<"$vok_bool">>, <<"
'$vok_bool'(V) -> is_boolean(V).
">>},
     {<<"$vok_float">>, <<"
'$vok_float'(V) -> is_float(V) orelse is_integer(V) orelse V =:= infinity orelse V =:= '-infinity' orelse V =:= nan.
">>},
     {<<"$vok_double">>, <<"
'$vok_double'(V) -> is_float(V) orelse is_integer(V) orelse V =:= infinity orelse V =:= '-infinity' orelse V =:= nan.
">>},
     {<<"$vok_string">>, <<"
'$vok_string'(V) -> is_binary(V) andalso unicode:characters_to_binary(V, utf8, utf8) =:= V.
">>},
     {<<"$vok_bytes">>, <<"
'$vok_bytes'(V) -> is_binary(V).
">>},
     {<<"$egroup">>, <<"
'$egroup'(Msg) -> erlang:error({protobuf_decode, truncated, #{what => group, message => Msg}}).
">>},
     {<<"$trailing">>, <<"
'$trailing'(Msg) -> erlang:error({protobuf_decode, unexpected_end_group, #{message => Msg}}).
">>}].
