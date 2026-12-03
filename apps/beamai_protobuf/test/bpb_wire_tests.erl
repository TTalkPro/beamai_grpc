-module(bpb_wire_tests).
-include_lib("eunit/include/eunit.hrl").

-define(DEC_ERR(Reason, Expr),
        ?assertError({protobuf_decode, Reason, _}, Expr)).

%% encoding.md 里的例子
spec_examples_test() ->
    ?assertEqual(<<1>>, bpb_wire:encode_varint(1)),
    ?assertEqual(<<16#96, 16#01>>, bpb_wire:encode_varint(150)),
    ?assertEqual({150, <<>>}, bpb_wire:decode_varint(<<16#96, 16#01>>)),
    %% message Test1 { int32 a = 1; } a = 150 → 08 96 01
    ?assertEqual(<<16#08, 16#96, 16#01>>,
                 iolist_to_binary([bpb_wire:encode_tag(1, varint),
                                   bpb_wire:encode_scalar(int32, 150)])),
    %% message Test2 { string b = 2; } b = "testing" → 12 07 74 65 73 74 69 6e 67
    ?assertEqual(<<16#12, 7, "testing">>,
                 iolist_to_binary([bpb_wire:encode_tag(2, len),
                                   bpb_wire:encode_scalar(string, <<"testing">>)])),
    %% packed repeated int32 [3, 270, 86942] → 22 06 03 8E 02 9E A7 05
    Packed = iolist_to_binary(bpb_wire:encode_packed(int32, [3, 270, 86942])),
    ?assertEqual(<<16#03, 16#8E, 16#02, 16#9E, 16#A7, 16#05>>, Packed),
    ?assertEqual([3, 270, 86942], bpb_wire:decode_packed(int32, Packed)).

negative_int32_is_ten_bytes_test() ->
    B = iolist_to_binary(bpb_wire:encode_scalar(int32, -1)),
    ?assertEqual(10, byte_size(B)),
    ?assertEqual(<<255, 255, 255, 255, 255, 255, 255, 255, 255, 1>>, B),
    ?assertEqual({-1, <<>>}, bpb_wire:decode_scalar(int32, B)),
    ?assertEqual({-1, <<>>}, bpb_wire:decode_scalar(int64, B)).

int32_decodes_low_32_bits_test() ->
    %% int32 字段收到超出范围的 varint 时取低 32 位（与 C++ 一致）
    B = bpb_wire:encode_varint(16#1_0000_0005),
    ?assertEqual({5, <<>>}, bpb_wire:decode_scalar(int32, B)),
    ?assertEqual({5, <<>>}, bpb_wire:decode_scalar(uint32, B)).

zigzag_table_test() ->
    %% encoding.md 的 zigzag 表
    Pairs = [{0, 0}, {-1, 1}, {1, 2}, {-2, 3},
             {16#7FFFFFFF, 16#FFFFFFFE}, {-16#80000000, 16#FFFFFFFF}],
    [begin
         ?assertEqual(U, bpb_wire:encode_zigzag(S)),
         ?assertEqual(S, bpb_wire:decode_zigzag(U))
     end || {S, U} <- Pairs].

varint_max_test() ->
    Max = 16#FFFFFFFFFFFFFFFF,
    B = bpb_wire:encode_varint(Max),
    ?assertEqual(10, byte_size(B)),
    ?assertEqual({Max, <<>>}, bpb_wire:decode_varint(B)).

varint_overflow_bits_dropped_test() ->
    %% 第 10 字节带了超出 64 位的位：丢弃高位
    B = <<255, 255, 255, 255, 255, 255, 255, 255, 255, 127>>,
    ?assertEqual({16#FFFFFFFFFFFFFFFF, <<>>}, bpb_wire:decode_varint(B)).

varint_errors_test() ->
    ?DEC_ERR(varint_too_long, bpb_wire:decode_varint(<<(binary:copy(<<255>>, 10))/binary, 1>>)),
    ?DEC_ERR(truncated, bpb_wire:decode_varint(<<255, 255>>)),
    ?DEC_ERR(truncated, bpb_wire:decode_varint(<<>>)),
    ?assertError({protobuf_encode, {out_of_range, varint, -1}, _}, bpb_wire:encode_varint(-1)),
    ?assertError({protobuf_encode, _, _}, bpb_wire:encode_varint(1 bsl 64)).

rest_is_preserved_test() ->
    ?assertEqual({300, <<"xyz">>}, bpb_wire:decode_varint(<<172, 2, "xyz">>)).

tag_test() ->
    ?assertEqual({1, varint, <<>>}, bpb_wire:decode_tag(<<8>>)),
    MaxF = 536870911,
    ?assertEqual({MaxF, i32, <<>>}, bpb_wire:decode_tag(bpb_wire:encode_tag(MaxF, i32))),
    ?DEC_ERR(invalid_tag, bpb_wire:decode_tag(<<0>>)),              % 字段号 0
    ?DEC_ERR(invalid_tag, bpb_wire:decode_tag(<<16#0E>>)),          % wire type 6
    ?DEC_ERR(invalid_tag, bpb_wire:decode_tag(bpb_wire:encode_varint(1 bsl 32))),
    ?assertError({protobuf_encode, {invalid_field_number, 0}, _}, bpb_wire:encode_tag(0, varint)).

len_test() ->
    ?assertEqual({<<"ab">>, <<"c">>}, bpb_wire:decode_len(<<2, "abc">>)),
    ?DEC_ERR(truncated, bpb_wire:decode_len(<<5, "abc">>)).

float_special_test() ->
    [?assertEqual({V, <<>>}, bpb_wire:decode_float(bpb_wire:encode_float(V)))
     || V <- [infinity, '-infinity', nan, 0.0, 1.5, -2.25]],
    [?assertEqual({V, <<>>}, bpb_wire:decode_double(bpb_wire:encode_double(V)))
     || V <- [infinity, '-infinity', nan, 0.0, 1.0e300, -5.0e-324]],
    %% 任意 NaN 位模式都解成 nan
    ?assertEqual({nan, <<>>}, bpb_wire:decode_float(<<16#7FC00001:32/little>>)),
    ?assertEqual({nan, <<>>}, bpb_wire:decode_double(<<16#FFF8000000000001:64/little>>)).

negative_zero_test() ->
    ?assertEqual(<<0, 0, 0, 16#80>>, bpb_wire:encode_float(-0.0)),
    ?assertEqual(<<0, 0, 0, 0, 0, 0, 0, 16#80>>, bpb_wire:encode_double(-0.0)),
    {F, <<>>} = bpb_wire:decode_double(bpb_wire:encode_double(-0.0)),
    ?assert(F =:= -0.0).

float_overflow_becomes_inf_test() ->
    ?assertEqual(bpb_wire:encode_float(infinity), bpb_wire:encode_float(1.0e300)),
    ?assertEqual(bpb_wire:encode_float('-infinity'), bpb_wire:encode_float(-1.0e300)).

integer_to_float_test() ->
    ?assertEqual(bpb_wire:encode_double(3.0), bpb_wire:encode_double(3)),
    ?assertEqual(bpb_wire:encode_float(3.0), bpb_wire:encode_float(3)).

scalar_range_test() ->
    Bad = [{int32, 1 bsl 31}, {int32, -(1 bsl 31) - 1}, {uint32, -1}, {uint32, 1 bsl 32},
           {int64, 1 bsl 63}, {uint64, 1 bsl 64}, {sint32, 1 bsl 31}, {fixed32, -1},
           {sfixed64, 1 bsl 63}, {bool, 1}, {string, "list"}, {enum, foo}],
    [?assertError({protobuf_encode, {bad_value, T, V}, _}, bpb_wire:encode_scalar(T, V))
     || {T, V} <- Bad].

bool_nonzero_is_true_test() ->
    ?assertEqual({true, <<>>}, bpb_wire:decode_scalar(bool, <<2>>)),
    ?assertEqual({true, <<>>}, bpb_wire:decode_scalar(bool, bpb_wire:encode_varint(1 bsl 40))).

packed_test() ->
    ?assertEqual([1.5, infinity], bpb_wire:decode_packed(double,
        iolist_to_binary(bpb_wire:encode_packed(double, [1.5, infinity])))),
    ?assertEqual([-1, 2], bpb_wire:decode_packed(sint64,
        iolist_to_binary(bpb_wire:encode_packed(sint64, [-1, 2])))),
    ?assertEqual([], bpb_wire:decode_packed(fixed32, <<>>)),
    ?DEC_ERR(truncated, bpb_wire:decode_packed(fixed32, <<1, 2, 3>>)),
    ?DEC_ERR(truncated, bpb_wire:decode_packed(int32, <<255>>)),
    ?assertError({protobuf_encode, {not_packable, string}, _},
                 bpb_wire:encode_packed(string, [<<>>])),
    ?assert(not bpb_wire:packable(bytes)).

split_field_test() ->
    F1 = iolist_to_binary([bpb_wire:encode_tag(1, varint), bpb_wire:encode_varint(300)]),
    F2 = iolist_to_binary([bpb_wire:encode_tag(2, len), bpb_wire:encode_len(<<"hi">>)]),
    F3 = iolist_to_binary([bpb_wire:encode_tag(3, i64), <<0:64>>]),
    F4 = iolist_to_binary([bpb_wire:encode_tag(4, i32), <<0:32>>]),
    Bin = <<F1/binary, F2/binary, F3/binary, F4/binary>>,
    {1, varint, F1, R1} = bpb_wire:split_field(Bin),
    {2, len, F2, R2} = bpb_wire:split_field(R1),
    {3, i64, F3, R3} = bpb_wire:split_field(R2),
    {4, i32, F4, <<>>} = bpb_wire:split_field(R3).

group_test() ->
    %% group 5 { field 1 varint; group 6 { field 2 len } }
    Inner = iolist_to_binary([bpb_wire:encode_tag(6, sgroup),
                              bpb_wire:encode_tag(2, len), bpb_wire:encode_len(<<"x">>),
                              bpb_wire:encode_tag(6, egroup)]),
    G = iolist_to_binary([bpb_wire:encode_tag(5, sgroup),
                          bpb_wire:encode_tag(1, varint), <<7>>, Inner,
                          bpb_wire:encode_tag(5, egroup)]),
    ?assertEqual({5, sgroup, G, <<"rest">>}, bpb_wire:split_field(<<G/binary, "rest">>)).

group_errors_test() ->
    Start = bpb_wire:encode_tag(5, sgroup),
    ?DEC_ERR(truncated, bpb_wire:split_field(Start)),
    ?DEC_ERR(mismatched_end_group,
             bpb_wire:split_field(<<Start/binary, (bpb_wire:encode_tag(6, egroup))/binary>>)),
    ?DEC_ERR(unexpected_end_group, bpb_wire:split_field(bpb_wire:encode_tag(5, egroup))),
    %% 嵌套 3 层，上限 2
    S = bpb_wire:encode_tag(1, sgroup), E = bpb_wire:encode_tag(1, egroup),
    Deep = <<S/binary, S/binary, S/binary, E/binary, E/binary, E/binary>>,
    ?DEC_ERR(max_depth, bpb_wire:split_field(Deep, 2)),
    ?assertMatch({1, sgroup, Deep, <<>>}, bpb_wire:split_field(Deep, 3)).

skip_truncated_test() ->
    ?DEC_ERR(truncated, bpb_wire:skip_field(i64, 1, <<1, 2, 3>>)),
    ?DEC_ERR(truncated, bpb_wire:skip_field(i32, 1, <<1>>)),
    ?DEC_ERR(truncated, bpb_wire:skip_field(len, 1, <<3, 1>>)).

scalar_wire_type_test() ->
    ?assertEqual(varint, bpb_wire:scalar_wire_type(enum)),
    ?assertEqual(i64, bpb_wire:scalar_wire_type(sfixed64)),
    ?assertEqual(i32, bpb_wire:scalar_wire_type(float)),
    ?assertEqual(len, bpb_wire:scalar_wire_type(bytes)).
