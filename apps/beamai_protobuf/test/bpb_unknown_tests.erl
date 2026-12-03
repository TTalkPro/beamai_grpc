-module(bpb_unknown_tests).
-include_lib("eunit/include/eunit.hrl").

sample() ->
    [{1, {varint, 150}},
     {2, {len, <<"abc">>}},
     {1, {varint, 7}},
     {3, {i64, <<1:64/little>>}},
     {4, {i32, <<2:32/little>>}},
     {5, {group, iolist_to_binary(bpb_unknown:encode_field(1, {varint, 9}))}}].

roundtrip_test() ->
    Bin = bpb_unknown:from_fields(sample()),
    ?assertEqual(sample(), bpb_unknown:fields(Bin)).

get_test() ->
    Bin = bpb_unknown:from_fields(sample()),
    ?assertEqual([{varint, 150}, {varint, 7}], bpb_unknown:get(Bin, 1)),
    ?assertEqual([], bpb_unknown:get(Bin, 99)).

delete_test() ->
    Bin = bpb_unknown:from_fields(sample()),
    ?assertEqual([F || {N, _} = F <- sample(), N =/= 1],
                 bpb_unknown:fields(bpb_unknown:delete(Bin, 1))),
    ?assertEqual(Bin, bpb_unknown:delete(Bin, 42)),
    ?assertEqual(<<>>, bpb_unknown:delete(<<>>, 1)).

empty_test() ->
    ?assertEqual([], bpb_unknown:fields(<<>>)).

truncated_test() ->
    ?assertError({protobuf_decode, truncated, _}, bpb_unknown:fields(<<16#12, 5, "ab">>)).

bad_field_test() ->
    ?assertError({protobuf_encode, {bad_unknown_field, 1, {i64, <<1>>}}, _},
                 bpb_unknown:encode_field(1, {i64, <<1>>})).
