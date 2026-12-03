-module(bg_timeout_tests).
-include_lib("eunit/include/eunit.hrl").

encode_test() ->
    ?assertEqual(<<"0n">>, bg_timeout:encode(0)),
    ?assertEqual(<<"1000000n">>, bg_timeout:encode(1)),
    ?assertEqual(<<"99999999n">>, bg_timeout:encode(99999999, nanosecond)),
    %% 9 位换单位，向上取整
    ?assertEqual(<<"100000u">>, bg_timeout:encode(100000000, nanosecond)),
    ?assertEqual(<<"100001u">>, bg_timeout:encode(100000001, nanosecond)),
    ?assertEqual(<<"1000000u">>, bg_timeout:encode(1000)),
    ?assertEqual(<<"100000m">>, bg_timeout:encode(100000)),
    ?assertEqual(<<"100000S">>, bg_timeout:encode(100000, second)),
    ?assertEqual(<<"1666667M">>, bg_timeout:encode(100000002, second)),
    %% 封顶 99999999H
    ?assertEqual(<<"99999999H">>, bg_timeout:encode(1 bsl 80, second)),
    %% 负数拒绝（§9.1）
    ?assertError(badarg, bg_timeout:encode(-1)).

eight_digits_test() ->
    [begin
         V = bg_timeout:encode(N, nanosecond),
         ?assert(byte_size(V) - 1 =< 8)
     end || N <- [0, 1, 99999999, 100000000, 123456789012, 1 bsl 60]].

decode_test() ->
    ?assertEqual({ok, 1000000000}, bg_timeout:decode(<<"1S">>)),
    ?assertEqual({ok, 3600000000000}, bg_timeout:decode(<<"1H">>)),
    ?assertEqual({ok, 120000000000}, bg_timeout:decode(<<"2M">>)),
    ?assertEqual({ok, 5000000}, bg_timeout:decode(<<"5m">>)),
    ?assertEqual({ok, 7000}, bg_timeout:decode(<<"7u">>)),
    ?assertEqual({ok, 9}, bg_timeout:decode(<<"9n">>)),
    ?assertEqual({ok, 99999999 * 3600000000000}, bg_timeout:decode(<<"99999999H">>)),
    [?assertEqual(error, bg_timeout:decode(B))
     || B <- [<<>>, <<"S">>, <<"1">>, <<"123456789S">>, <<"-1S">>, <<"1x">>, <<"1.5S">>,
              <<"1s">>, <<" 1S">>]].

deadline_test() ->
    ?assertEqual(undefined, bg_timeout:to_header(infinity)),
    ?assertEqual({ok, infinity}, bg_timeout:from_header(undefined)),
    ?assertEqual(infinity, bg_timeout:remaining(infinity)),
    D = bg_timeout:deadline(5000),
    R = bg_timeout:remaining(D),
    ?assert(R =< 5000 andalso R > 4000),
    {ok, D2} = bg_timeout:from_header(<<"1S">>),
    ?assert(bg_timeout:remaining(D2) > 900),
    ?assertEqual(error, bg_timeout:from_header(<<"bad">>)),
    ?assertEqual(0, bg_timeout:remaining(erlang:monotonic_time(millisecond) - 10)),
    ?assertEqual(<<"0n">>, bg_timeout:to_header(erlang:monotonic_time(millisecond) - 10)).
