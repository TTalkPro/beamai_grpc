-module(bg_metadata_tests).
-include_lib("eunit/include/eunit.hrl").

keys_test() ->
    [?assert(bg_metadata:valid_key(K)) || K <- [<<"a">>, <<"x-trace-id">>, <<"a.b_c-9">>, <<"trace-proto-bin">>]],
    [?assertNot(bg_metadata:valid_key(K)) || K <- [<<>>, <<"A">>, <<"a b">>, <<"a:b">>, <<"ü"/utf8>>, foo]],
    [?assert(bg_metadata:is_reserved(K))
     || K <- [<<":path">>, <<"grpc-status">>, <<"grpc-foo">>, <<"te">>, <<"content-type">>, <<"connection">>,
              <<"user-agent">>]],
    [?assertNot(bg_metadata:is_reserved(K)) || K <- [<<"authorization">>, <<"grpcx">>]],
    ?assert(bg_metadata:is_binary_key(<<"x-bin">>)),
    ?assertNot(bg_metadata:is_binary_key(<<"-bin">>)),
    ?assertNot(bg_metadata:is_binary_key(<<"bin">>)).

validate_test() ->
    ?assertEqual(ok, bg_metadata:validate([{<<"a">>, <<"v v">>}, {<<"b-bin">>, <<0, 255>>}])),
    ?assertEqual({error, {invalid_key, <<"A">>}}, bg_metadata:validate([{<<"A">>, <<"v">>}])),
    ?assertEqual({error, {reserved_key, <<"grpc-x">>}}, bg_metadata:validate([{<<"grpc-x">>, <<"v">>}])),
    ?assertEqual({error, {invalid_value, <<"a">>}}, bg_metadata:validate([{<<"a">>, <<"\n">>}])),
    ?assertError({bg_metadata, {invalid_value, <<"a">>}}, bg_metadata:to_headers([{<<"a">>, <<1>>}])).

%% -bin：发不带 padding；收时有无 padding 都接受，按逗号拆分
binary_values_test() ->
    ?assertEqual([{<<"x-bin">>, <<"YQ">>}, {<<"t">>, <<"v">>}],
                 bg_metadata:to_headers([{<<"x-bin">>, <<"a">>}, {<<"t">>, <<"v">>}])),
    ?assertEqual([{<<"x-bin">>, <<"a">>}], bg_metadata:from_headers([{<<"x-bin">>, <<"YQ==">>}])),
    ?assertEqual([{<<"x-bin">>, <<"a">>}], bg_metadata:from_headers([{<<"x-bin">>, <<"YQ">>}])),
    ?assertEqual([{<<"x-bin">>, <<"a">>}, {<<"x-bin">>, <<"b">>}],
                 bg_metadata:from_headers([{<<"x-bin">>, <<"YQ, Yg==">>}])),
    %% 解不开的丢掉，不报错
    ?assertEqual([{<<"x-bin">>, <<"b">>}], bg_metadata:from_headers([{<<"x-bin">>, <<"!!!,Yg">>}])).

from_headers_test() ->
    Hs = [{<<":path">>, <<"/a/b">>}, {<<"content-type">>, <<"application/grpc">>},
          {<<"grpc-timeout">>, <<"1S">>}, {<<"te">>, <<"trailers">>},
          {<<"authorization">>, <<" Bearer x ">>}, {<<"k">>, <<"1">>}, {<<"k">>, <<"2">>},
          {<<"Bad Key">>, <<"v">>},
          %% 不合法的 ASCII 值不报错，原样接受
          {<<"odd">>, <<"caf", 233, "\t">>}],
    ?assertEqual([{<<"authorization">>, <<"Bearer x">>}, {<<"k">>, <<"1">>}, {<<"k">>, <<"2">>},
                  {<<"odd">>, <<"caf", 233>>}],
                 bg_metadata:from_headers(Hs)).

helpers_test() ->
    Md0 = bg_metadata:add(<<"a">>, <<"1">>, bg_metadata:new()),
    Md1 = bg_metadata:add(<<"b">>, <<"2">>, bg_metadata:add(<<"a">>, <<"3">>, Md0)),
    ?assertEqual(<<"1">>, bg_metadata:get(<<"a">>, Md1)),
    ?assertEqual([<<"1">>, <<"3">>], bg_metadata:get_all(<<"a">>, Md1)),
    ?assertEqual(undefined, bg_metadata:get(<<"z">>, Md1)),
    ?assertEqual(d, bg_metadata:get(<<"z">>, Md1, d)),
    ?assertEqual([{<<"a">>, <<"9">>}, {<<"b">>, <<"2">>}], bg_metadata:put(<<"a">>, <<"9">>, Md1)),
    ?assertEqual(Md1 ++ [{<<"c">>, <<"0">>}], bg_metadata:put(<<"c">>, <<"0">>, Md1)),
    ?assertEqual([{<<"b">>, <<"2">>}], bg_metadata:delete(<<"a">>, Md1)),
    ?assertEqual([<<"a">>, <<"b">>], bg_metadata:keys(Md1)),
    ?assertEqual(Md0 ++ Md1, bg_metadata:merge(Md0, Md1)).

%% name + value + 32，-bin 按 base64 之后的长度
size_test() ->
    ?assertEqual(1 + 1 + 32, bg_metadata:size([{<<"a">>, <<"b">>}])),
    ?assertEqual(5 + 2 + 32, bg_metadata:size([{<<"x-bin">>, <<"a">>}])),
    ?assertEqual(5 + 4 + 32, bg_metadata:size([{<<"x-bin">>, <<"abc">>}])),
    ?assertEqual(bg_metadata:wire_size(bg_metadata:to_headers([{<<"x-bin">>, <<"abcde">>}])),
                 bg_metadata:size([{<<"x-bin">>, <<"abcde">>}])).

trim_test() ->
    ?assertEqual(<<"a b">>, bg_metadata:trim(<<" \ta b\t ">>)),
    ?assertEqual(<<255>>, bg_metadata:trim(<<" ", 255, " ">>)),
    ?assertEqual(<<>>, bg_metadata:trim(<<"   ">>)).
