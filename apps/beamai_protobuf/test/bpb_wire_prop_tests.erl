-module(bpb_wire_prop_tests).
-moduledoc """
bpb_wire / bpb_unknown / bpb_utf8 的性质测试。

以 gpb（test 档依赖，只作对拍）的解释式编解码为参照：同一个单字段消息，
我们编出的字节必须与 gpb 相同，gpb 编出的字节我们必须解回同样的值。
""".
-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

-define(NUMTESTS, 1000).

props_test_() ->
    Props = [{varint_roundtrip, prop_varint_roundtrip()},
             {varint_vs_gpb, prop_varint_vs_gpb()},
             {zigzag_roundtrip, prop_zigzag_roundtrip()},
             {scalar_vs_gpb, prop_scalar_vs_gpb()},
             {packed_vs_gpb, prop_packed_vs_gpb()},
             {packed_roundtrip, prop_packed_roundtrip()},
             {unknown_roundtrip, prop_unknown_roundtrip()},
             {truncated_prefix_fails, prop_truncated_prefix_fails()},
             {utf8_agrees, prop_utf8_agrees()}],
    [{atom_to_list(Name), {timeout, 120, ?_test(check(P))}} || {Name, P} <- Props].

%% 安静运行；失败时把反例放进断言错误里。
check(P) ->
    case proper:quickcheck(P, [{numtests, ?NUMTESTS}, quiet]) of
        true -> ok;
        _ -> erlang:error({property_failed, proper:counterexample()})
    end.

%%--------------------------------------------------------------------
%% 生成器
%%--------------------------------------------------------------------

uint(Bits) -> integer(0, (1 bsl Bits) - 1).
sint(Bits) -> integer(-(1 bsl (Bits - 1)), (1 bsl (Bits - 1)) - 1).

%% 偏向边界值的整数
edgy(Gen, Edges) -> frequency([{3, Gen}, {1, elements(Edges)}]).

float32() ->
    ?LET(Bits, uint(32), element(1, bpb_wire:decode_float(<<Bits:32/little>>))).
float64() ->
    frequency([{5, ?LET(Bits, uint(64), element(1, bpb_wire:decode_double(<<Bits:64/little>>)))},
               {1, elements([0.0, -0.0, infinity, '-infinity', nan])}]).

scalar() ->
    oneof([{int32, edgy(sint(32), [0, -1, -(1 bsl 31), (1 bsl 31) - 1])},
           {int64, edgy(sint(64), [0, -1, -(1 bsl 63), (1 bsl 63) - 1])},
           {uint32, edgy(uint(32), [0, (1 bsl 32) - 1])},
           {uint64, edgy(uint(64), [0, (1 bsl 64) - 1])},
           {sint32, edgy(sint(32), [0, -1, -(1 bsl 31)])},
           {sint64, edgy(sint(64), [0, -1, -(1 bsl 63)])},
           {fixed32, uint(32)}, {sfixed32, sint(32)},
           {fixed64, uint(64)}, {sfixed64, sint(64)},
           {bool, boolean()},
           {float, float32()}, {double, float64()},
           {string, utf8()}, {bytes, binary()}]).

numeric_list() ->
    ?LET({T, _}, ?SUCHTHAT({T0, _}, scalar(), bpb_wire:packable(T0)),
         {T, list(element(2, gen_for(T)))}).

gen_for(T) ->
    %% 取 scalar() 里同类型的生成器
    {T, case T of
            int32 -> sint(32); int64 -> sint(64);
            uint32 -> uint(32); uint64 -> uint(64);
            sint32 -> sint(32); sint64 -> sint(64);
            fixed32 -> uint(32); sfixed32 -> sint(32);
            fixed64 -> uint(64); sfixed64 -> sint(64);
            bool -> boolean(); float -> float32(); double -> float64()
        end}.

field_number() -> edgy(integer(1, 536870911), [1, 15, 16, 2047, 2048, 536870911]).

unknown_field() ->
    ?LET(F, field_number(),
         oneof([{F, {varint, uint(64)}},
                {F, {i64, ?LET(N, uint(64), <<N:64/little>>)}},
                {F, {i32, ?LET(N, uint(32), <<N:32/little>>)}},
                {F, {len, binary()}},
                {F, {group, ?LET(Inner, list({integer(1, 100), {varint, uint(64)}}),
                                 bpb_unknown:from_fields(Inner))}}])).

%%--------------------------------------------------------------------
%% gpb 参照
%%--------------------------------------------------------------------

gpb_defs(Type, Occurrence, Opts) ->
    Fields = gpb:proplists_to_field_records(
               [[{name, a}, {fnum, 1}, {rnum, 2}, {type, Type},
                 {occurrence, Occurrence}, {opts, Opts}]]),
    [{{msg, m}, Fields}].

same(A, B) when is_list(A), is_list(B), length(A) =:= length(B) ->
    lists:all(fun({X, Y}) -> same(X, Y) end, lists:zip(A, B));
same(A, B) -> A =:= B.

%%--------------------------------------------------------------------
%% 性质
%%--------------------------------------------------------------------

prop_varint_roundtrip() ->
    ?FORALL({N, Tail}, {uint(64), binary()},
            bpb_wire:decode_varint(<<(bpb_wire:encode_varint(N))/binary, Tail/binary>>)
                =:= {N, Tail}).

prop_varint_vs_gpb() ->
    ?FORALL(N, uint(64), bpb_wire:encode_varint(N) =:= gpb:encode_varint(N)).

prop_zigzag_roundtrip() ->
    ?FORALL(N, sint(64), bpb_wire:decode_zigzag(bpb_wire:encode_zigzag(N)) =:= N).

prop_scalar_vs_gpb() ->
    ?FORALL({Type, V}, scalar(),
            begin
                Defs = gpb_defs(Type, optional, []),
                Ours = iolist_to_binary([bpb_wire:encode_tag(1, bpb_wire:scalar_wire_type(Type)),
                                         bpb_wire:encode_scalar(Type, V)]),
                Theirs = iolist_to_binary(gpb:encode_msg({m, V}, Defs)),
                {1, _, AfterTag} = bpb_wire:decode_tag(Theirs),
                {Decoded, <<>>} = bpb_wire:decode_scalar(Type, AfterTag),
                ?WHENFAIL(io:format(user, "~p ~p~nours   ~p~ntheirs ~p~n",
                                    [Type, V, Ours, Theirs]),
                          Ours =:= Theirs andalso same(Decoded, V))
            end).

prop_packed_vs_gpb() ->
    ?FORALL({Type, Vs}, ?SUCHTHAT({_, L}, numeric_list(), L =/= []),
            begin
                Defs = gpb_defs(Type, repeated, [packed]),
                Body = iolist_to_binary(bpb_wire:encode_packed(Type, Vs)),
                Ours = iolist_to_binary([bpb_wire:encode_tag(1, len), bpb_wire:encode_len(Body)]),
                Theirs = iolist_to_binary(gpb:encode_msg({m, Vs}, Defs)),
                {m, GpbVs} = gpb:decode_msg(Ours, m, Defs),
                ?WHENFAIL(io:format(user, "~p ~p~nours   ~p~ntheirs ~p~n",
                                    [Type, Vs, Ours, Theirs]),
                          Ours =:= Theirs andalso same(GpbVs, Vs))
            end).

prop_packed_roundtrip() ->
    ?FORALL({Type, Vs}, numeric_list(),
            same(bpb_wire:decode_packed(Type, iolist_to_binary(bpb_wire:encode_packed(Type, Vs))),
                 Vs)).

prop_unknown_roundtrip() ->
    ?FORALL(Fields, list(unknown_field()),
            bpb_unknown:fields(bpb_unknown:from_fields(Fields)) =:= Fields).

%% 一个完整字段的任何严格前缀都必须报 protobuf_decode 错误，不能静默成功。
prop_truncated_prefix_fails() ->
    ?FORALL({Field, Cut}, {unknown_field(), nat()},
            begin
                Bin = iolist_to_binary(bpb_unknown:encode_field(element(1, Field),
                                                                element(2, Field))),
                N = Cut rem byte_size(Bin),
                <<Prefix:N/binary, _/binary>> = Bin,
                try bpb_wire:split_field(Prefix) of
                    _ -> false
                catch error:{protobuf_decode, _, _} -> true
                end
            end).

prop_utf8_agrees() ->
    ?FORALL(B, oneof([utf8(), binary()]),
            bpb_utf8:valid(B) =:= reference_utf8(B)).

reference_utf8(<<>>) -> true;
reference_utf8(<<_/utf8, R/binary>>) -> reference_utf8(R);
reference_utf8(_) -> false.
