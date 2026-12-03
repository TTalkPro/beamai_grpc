-module(bgc_tests).
-moduledoc "客户端的纯函数：target 解析、退避。".
-include_lib("eunit/include/eunit.hrl").

parse_target_test_() ->
    P = fun beamai_grpc_client:parse_target/1,
    [?_assertEqual({ok, [{"localhost", 50051}]}, P("localhost:50051")),
     ?_assertEqual({ok, [{"localhost", 50051}]}, P(<<"dns:///localhost:50051">>)),
     ?_assertEqual({ok, [{{1, 2, 3, 4}, 1}, {{1, 2, 3, 5}, 2}]}, P("ipv4:1.2.3.4:1,1.2.3.5:2")),
     ?_assertEqual({ok, [{{0, 0, 0, 0, 0, 0, 0, 1}, 443}]}, P("ipv6:[::1]:443")),
     ?_assertEqual({ok, [{"h", 1}]}, P({"h", 1})),
     ?_assertEqual({ok, [{"a", 1}, {"b", 2}]}, P([{"a", 1}, {"b", 2}])),
     ?_assertEqual(error, P("ipv4:1.2.3:1")),
     ?_assertEqual(error, P("host")),
     ?_assertEqual(error, P("host:0")),
     ?_assertEqual(error, P("host:99999")),
     ?_assertEqual(error, P([{"a", 0}])),
     ?_assertEqual(error, P(""))].

%% 规范的序列：1 s 起，乘 1.6，上限 120 s；抖动 ±20%；连接超时不小于 20 s
backoff_test() ->
    Mid = fun() -> 0.5 end,
    B0 = bgc_backoff:new(#{rand => Mid}),
    {T1, D1, B1} = bgc_backoff:attempt(0, B0),
    ?assertEqual({20000, 1000}, {T1, D1}),
    {_, D2, B2} = bgc_backoff:attempt(0, B1),
    ?assertEqual(1600, D2),
    {_, D3, _} = bgc_backoff:attempt(0, B2),
    ?assertEqual(2560, D3),
    %% 多次之后封顶
    Bn = lists:foldl(fun(_, B) -> element(3, bgc_backoff:attempt(0, B)) end, B0, lists:seq(1, 30)),
    {Tn, Dn, _} = bgc_backoff:attempt(0, Bn),
    ?assertEqual({120000, 120000}, {Tn, Dn}),
    %% 抖动的两端
    {_, Lo, _} = bgc_backoff:attempt(0, element(3, bgc_backoff:attempt(0, bgc_backoff:new(#{rand => fun() -> 0.0 end})))),
    {_, Hi, _} = bgc_backoff:attempt(0, element(3, bgc_backoff:attempt(0, bgc_backoff:new(#{rand => fun() -> 0.999999 end})))),
    ?assertEqual(1280, Lo),
    ?assertEqual(1920, Hi),
    %% 重置
    ?assertMatch({_, 1000, _}, bgc_backoff:attempt(0, bgc_backoff:reset(Bn))).
