-module(bgc_tests).
-moduledoc "客户端的纯函数：target 解析、退避。".
-include_lib("eunit/include/eunit.hrl").

parse_target_test_() ->
    P = fun bgc_resolver:parse_target/1,
    S = fun(As) -> {ok, bgc_resolver_static, As} end,
    D = fun(HP) -> {ok, bgc_resolver_dns, HP} end,
    [?_assertEqual(D({"localhost", 50051}), P("localhost:50051")),
     ?_assertEqual(D({"localhost", 50051}), P(<<"dns:///localhost:50051">>)),
     ?_assertEqual(D({"example.com", 443}), P("dns:example.com")),
     ?_assertEqual(D({{10, 0, 0, 1}, 8080}), P("10.0.0.1:8080")),
     ?_assertEqual(D({{0, 0, 0, 0, 0, 0, 0, 1}, 50051}), P("[::1]:50051")),
     ?_assertEqual(D({"example.com", 443, [{{8, 8, 8, 8}, 53}]}), P("dns://8.8.8.8/example.com:443")),
     ?_assertEqual(D({"example.com", 1, [{{8, 8, 4, 4}, 5353}]}), P("dns://8.8.4.4:5353/example.com:1")),
     ?_assertEqual(error, P("dns://ns.example/example.com:443")),
     ?_assertEqual(error, P("dns://8.8.8.8:0/example.com:443")),
     ?_assertEqual(S([{{1, 2, 3, 4}, 1}, {{1, 2, 3, 5}, 2}]), P("ipv4:1.2.3.4:1,1.2.3.5:2")),
     ?_assertEqual(S([{{0, 0, 0, 0, 0, 0, 0, 1}, 443}, {{0, 0, 0, 0, 0, 0, 0, 2}, 1}]), P("ipv6:[::1]:443,[::2]:1")),
     ?_assertEqual(S([{unix, <<"/tmp/s">>}]), P("unix:/tmp/s")),
     ?_assertEqual(S([{unix, <<"/tmp/s">>}]), P("unix:///tmp/s")),
     ?_assertEqual(S([{unix, <<"rel/s">>}]), P("unix:rel/s")),
     ?_assertEqual(S([{unix, <<0, "abs">>}]), P("unix-abstract:abs")),
     ?_assertEqual(S([{"h", 1}]), P({"h", 1})),
     ?_assertEqual(S([{"a", 1}, {"b", 2}]), P([{"a", 1}, {"b", 2}])),
     ?_assertEqual(error, P("ipv4:1.2.3:1")),
     ?_assertEqual(error, P("host:0")),
     ?_assertEqual(error, P("host:99999")),
     ?_assertEqual(error, P([{"a", 0}])),
     ?_assertEqual(error, P("")),
     %% 自定义 scheme
     fun() ->
             ok = bgc_resolver:register("mine", bgc_resolver_static),
             ?assertEqual({error, builtin}, bgc_resolver:register("dns", bgc_resolver_static)),
             ok = bgc_resolver:unregister("mine")
     end].

service_config_test_() ->
    Parse = fun bgc_service_config:parse/1,
    Json = <<"{\"loadBalancingConfig\":[{\"weird\":{}},{\"round_robin\":{}}],
               \"methodConfig\":[
                 {\"name\":[{\"service\":\"a.S\",\"method\":\"M\"}],\"timeout\":\"1.5s\",\"waitForReady\":true,
                  \"retryPolicy\":{\"maxAttempts\":9,\"initialBackoff\":\"0.1s\",\"maxBackoff\":\"1s\",
                                   \"backoffMultiplier\":2,\"retryableStatusCodes\":[\"UNAVAILABLE\",14,\"aborted\"]}},
                 {\"name\":[{\"service\":\"a.S\"}],\"maxResponseMessageBytes\":10},
                 {\"name\":[{}],\"timeout\":\"0.000000001s\"}],
               \"retryThrottling\":{\"maxTokens\":10,\"tokenRatio\":0.1}}">>,
    {ok, C} = Parse(Json),
    MC = fun(S, M) -> bgc_service_config:method_config(C, S, M) end,
    [?_assertEqual({round_robin, #{}}, maps:get(lb, C)),
     ?_assertEqual(#{max_tokens => 10, token_ratio_milli => 100}, maps:get(throttling, C)),
     ?_assertMatch(#{timeout := 1500, wait_for_ready := true,
                     retry := #{max_attempts := 5, initial_backoff := 100, max_backoff := 1000,
                                codes := [unavailable, unavailable, aborted]}}, MC(<<"a.S">>, <<"M">>)),
     ?_assertEqual(#{max_response => 10}, MC(<<"a.S">>, <<"Other">>)),
     ?_assertEqual(#{timeout => 1}, MC(<<"b.S">>, <<"X">>)),
     ?_assertMatch({ok, #{lb := {pick_first, #{shuffle := true}}}},
                   Parse(#{<<"loadBalancingConfig">> => [#{<<"pick_first">> => #{<<"shuffleAddressList">> => true}}]})),
     ?_assertMatch({ok, #{lb := {round_robin, _}}}, Parse(#{<<"loadBalancingPolicy">> => <<"round_robin">>})),
     ?_assertEqual({ok, bgc_service_config:empty()}, Parse(<<"{}">>)),
     %% 不合法
     [?_assertMatch({error, _}, Parse(Bad)) || Bad <- [
         <<"not json">>, <<"[]">>,
         #{<<"loadBalancingConfig">> => [#{<<"weird">> => #{}}]},
         #{<<"methodConfig">> => [#{<<"name">> => [#{<<"method">> => <<"M">>}]}]},
         #{<<"methodConfig">> => [#{<<"name">> => [#{}]}, #{<<"name">> => [#{}]}]},
         #{<<"methodConfig">> => [#{<<"timeout">> => <<"1">>}]},
         #{<<"methodConfig">> => [#{<<"timeout">> => <<"0s">>}]},
         #{<<"methodConfig">> => [#{<<"retryPolicy">> => #{<<"maxAttempts">> => 1}}]},
         #{<<"methodConfig">> => [#{<<"retryPolicy">> => #{<<"maxAttempts">> => 3, <<"initialBackoff">> => <<"1s">>,
                                                          <<"maxBackoff">> => <<"1s">>, <<"backoffMultiplier">> => 2,
                                                          <<"retryableStatusCodes">> => []}}]},
         #{<<"methodConfig">> => [#{<<"retryPolicy">> => #{<<"maxAttempts">> => 3, <<"initialBackoff">> => <<"1s">>,
                                                          <<"maxBackoff">> => <<"1s">>, <<"backoffMultiplier">> => 2,
                                                          <<"retryableStatusCodes">> => [<<"NOPE">>]}}]},
         #{<<"retryThrottling">> => #{<<"maxTokens">> => 0, <<"tokenRatio">> => 1}}]]].

hedging_service_config_test_() ->
    Parse = fun bgc_service_config:parse/1,
    H = fun(Extra) ->
                maps:merge(#{<<"maxAttempts">> => 3, <<"hedgingDelay">> => <<"0.1s">>,
                             <<"nonFatalStatusCodes">> => [<<"UNAVAILABLE">>]}, Extra)
        end,
    MC = fun(C) -> maps:get(hedge, bgc_service_config:method_config(C, <<"a.S">>, <<"M">>)) end,
    {ok, C1} = Parse(#{<<"methodConfig">> =>
                           [#{<<"name">> => [#{<<"service">> => <<"a.S">>, <<"method">> => <<"M">>}],
                             <<"hedgingPolicy">> => H(#{})}]}),
    {ok, C2} = Parse(#{<<"methodConfig">> =>
                           [#{<<"name">> => [#{<<"service">> => <<"a.S">>, <<"method">> => <<"M">>}],
                             <<"hedgingPolicy">> => H(#{<<"hedgingDelay">> => <<"0s">>})}]}),
    {ok, C3} = Parse(#{<<"methodConfig">> =>
                           [#{<<"name">> => [#{<<"service">> => <<"a.S">>, <<"method">> => <<"M">>}],
                             <<"hedgingPolicy">> => H(#{<<"maxAttempts">> => 9})}]}),
    [?_assertEqual(#{max_attempts => 3, delay => 100, codes => [unavailable]}, MC(C1)),
     %% hedgingDelay 可以是 0（立即把所有尝试都发出去）
     ?_assertEqual(#{max_attempts => 3, delay => 0, codes => [unavailable]}, MC(C2)),
     %% maxAttempts 超过 5 按 5
     ?_assertEqual(#{max_attempts => 5, delay => 100, codes => [unavailable]}, MC(C3)),
     %% nonFatalStatusCodes 可以省
     ?_assertMatch({ok, _},
                   Parse(#{<<"methodConfig">> =>
                               [#{<<"name">> => [#{<<"service">> => <<"a.S">>}],
                                 <<"hedgingPolicy">> => #{<<"maxAttempts">> => 2}}]})),
     %% nonFatalStatusCodes 可以是空表（repeated 字段）
     ?_assertMatch({ok, _},
                   Parse(#{<<"methodConfig">> =>
                               [#{<<"name">> => [#{<<"service">> => <<"a.S">>}],
                                 <<"hedgingPolicy">> => H(#{<<"nonFatalStatusCodes">> => []})}]})),
     %% 不合法
     ?_assertMatch({error, _},
                   Parse(#{<<"methodConfig">> => [#{<<"hedgingPolicy">> => H(#{<<"maxAttempts">> => 1})}]})),
     ?_assertMatch({error, _},
                   Parse(#{<<"methodConfig">> =>
                               [#{<<"hedgingPolicy">> => H(#{<<"nonFatalStatusCodes">> => [<<"NOPE">>]})}]})),
     ?_assertMatch({error, _},
                   Parse(#{<<"methodConfig">> => [#{<<"hedgingPolicy">> => H(#{<<"hedgingDelay">> => <<"1">>})}]})),
     %% retryPolicy 与 hedgingPolicy 互斥（A6 的 oneof）
     ?_assertMatch({error, _},
                   Parse(#{<<"methodConfig">> =>
                               [#{<<"retryPolicy">> => #{<<"maxAttempts">> => 2,
                                                     <<"initialBackoff">> => <<"1s">>,
                                                     <<"maxBackoff">> => <<"1s">>,
                                                     <<"backoffMultiplier">> => 2,
                                                     <<"retryableStatusCodes">> => [<<"UNAVAILABLE">>]},
                                 <<"hedgingPolicy">> => H(#{})}]}))].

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

%% gRFC A2：TXT 记录里的 choice
txt_service_config_test_() ->
    F = fun(Records) -> bgc_service_config:from_txt(Records, "web-1") end,
    T = fun(Cs) -> [["grpc_config=", json:encode(Cs)]] end,
    SC = #{<<"loadBalancingConfig">> => [#{<<"round_robin">> => #{}}]},
    RR = {ok, (bgc_service_config:empty())#{lb := {round_robin, #{}}}},
    [?_assertEqual(none, F([])),
     ?_assertEqual(none, F([["v=spf1 -all"]])),
     ?_assertEqual(RR, F(T([#{<<"serviceConfig">> => SC}]))),
     %% 一条记录拆成多个字符串
     ?_assertEqual(RR, F([["grpc_config=[{\"service", "Config\": {\"loadBalancingConfig\": [{\"round_robin\": {}}]}}]"]])),
     ?_assertEqual(RR, F(T([#{<<"clientLanguage">> => [<<"java">>], <<"serviceConfig">> => #{}},
                            #{<<"clientLanguage">> => [<<"ERLANG">>], <<"serviceConfig">> => SC}]))),
     ?_assertEqual(none, F(T([#{<<"clientLanguage">> => [<<"go">>], <<"serviceConfig">> => SC}]))),
     ?_assertEqual(none, F(T([#{<<"percentage">> => 0, <<"serviceConfig">> => SC}]))),
     ?_assertEqual(RR, F(T([#{<<"clientHostname">> => [<<"web-1">>], <<"serviceConfig">> => SC}]))),
     ?_assertEqual(none, F(T([#{<<"clientHostname">> => [<<"web-2">>], <<"serviceConfig">> => SC}]))),
     ?_assertMatch({error, {bad_choice, _}}, F(T([#{<<"serviceConfig">> => SC, <<"extra">> => 1}]))),
     ?_assertMatch({error, {bad_choice, _}}, F(T([#{<<"percentage">> => 101, <<"serviceConfig">> => SC}]))),
     ?_assertMatch({error, {bad_choice, _}}, F(T([#{<<"clientLanguage">> => [<<"go">>]}]))),
     ?_assertMatch({error, {bad_json, _}}, F([["grpc_config=[{"]])),
     ?_assertMatch({error, choices_not_a_list}, F([["grpc_config={}"]])),
     ?_assertEqual({error, multiple_grpc_config_records}, F(T([]) ++ T([]))),
     %% 选中的 serviceConfig 本身不合法
     ?_assertMatch({error, _}, F(T([#{<<"serviceConfig">> => #{<<"retryThrottling">> => #{<<"maxTokens">> => 0}}}])))].

%% channelz 显示的 target：用户写的样子
channelz_target_name_test_() ->
    F = fun(T) -> bgc_channel:target_name(T, bgc_resolver_static, parsed) end,
    [?_assertEqual(<<"dns:///a:1">>, F(<<"dns:///a:1">>)),
     ?_assertEqual(<<"h:2">>, F("h:2")),
     ?_assertEqual(<<"h:3">>, F({"h", 3})),
     ?_assertEqual(<<"[::1]:4">>, F({{0,0,0,0,0,0,0,1}, 4})),
     ?_assertEqual(<<"a:1,127.0.0.1:2">>, F([{"a", 1}, {{127,0,0,1}, 2}])),
     ?_assertEqual(<<"{bgc_resolver_static,parsed}">>, F({weird}))].
