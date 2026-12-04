-module(bgc_orca_tests).
-include_lib("eunit/include/eunit.hrl").

cnt() -> counters:new(18, []).

cfg(Over) -> maps:merge(bgc_orca:default_config(), Over).

report_roundtrip_test() ->
    R = #{cpu_utilization => 0.5, rps_fractional => 10.0, utilization => #{<<"q">> => 0.1}},
    Bin = bg_orca:encode(R),
    {ok, Defaults} = bg_orca:decode(<<>>),   % proto3：解码结果带全部字段的缺省值
    ?assertEqual({ok, maps:merge(Defaults, R)}, bgc_orca:load_report([{<<"x">>, <<"y">>}, {bg_orca:trailer_key(), Bin}])),
    ?assertEqual(none, bgc_orca:load_report([])),
    ?assertEqual(none, bgc_orca:load_report([{bg_orca:trailer_key(), <<255, 255>>}])),
    %% application_utilization 优先于 cpu
    ?assertEqual({0.2, 10.0, 0.0}, bg_orca:load(R#{application_utilization => 0.2})),
    ?assertEqual({0.5, 10.0, 0.0}, bg_orca:load(R)).

weight_test() ->
    C = cnt(),
    Cfg = cfg(#{blackout_period => 0, error_utilization_penalty => 0.0}),
    Now = erlang:system_time(millisecond),
    ?assertEqual(0.0, bgc_orca:weight(C, Cfg, Now)),
    %% utilization 或 qps 为 0 的报告不算
    ok = bgc_orca:record(C, #{cpu_utilization => 0.0, rps_fractional => 5.0}),
    ok = bgc_orca:record(C, #{cpu_utilization => 0.5}),
    ?assertEqual(0.0, bgc_orca:weight(C, Cfg, Now)),
    ok = bgc_orca:record(C, #{cpu_utilization => 0.5, rps_fractional => 100.0, eps => 10.0}),
    ?assertEqual(200.0, bgc_orca:weight(C, Cfg, Now)),
    %% 错误率惩罚：100 / (0.5 + 10/100 * 1.0)
    ?assert(abs(bgc_orca:weight(C, Cfg#{error_utilization_penalty => 1.0}, Now) - 100 / 0.6) < 1.0e-6).

blackout_and_expiry_test() ->
    C = cnt(),
    Cfg = cfg(#{blackout_period => 1000, weight_expiration_period => 5000, error_utilization_penalty => 0.0}),
    ok = bgc_orca:record(C, #{cpu_utilization => 1.0, rps_fractional => 10.0}),
    Now = erlang:system_time(millisecond),
    ?assertEqual(0.0, bgc_orca:weight(C, Cfg, Now)),              % blackout 里
    ?assertEqual(10.0, bgc_orca:weight(C, Cfg, Now + 1500)),      % blackout 过了
    ?assertEqual(0.0, bgc_orca:weight(C, Cfg, Now + 6000)),       % 过期：清零 non_empty_since
    ?assertEqual(0, counters:get(C, 18)),
    ok = bgc_orca:record(C, #{cpu_utilization => 1.0, rps_fractional => 10.0}),
    Now2 = erlang:system_time(millisecond),
    ?assertEqual(0.0, bgc_orca:weight(C, Cfg, Now2)),             % 又一次 blackout
    ?assertEqual(10.0, bgc_orca:weight(C, Cfg, Now2 + 1000)).

%% 调度表：一轮里出现次数与权重成正比；不到两个非零权重时不用
schedule_test() ->
    ?assertEqual(undefined, bgc_channel:schedule([0.0, 0.0])),
    ?assertEqual(undefined, bgc_channel:schedule([5.0, 0.0])),
    S = bgc_channel:schedule([1000.0, 100.0, 500.0]),
    Count = fun(I) -> length([X || X <- tuple_to_list(S), X =:= I]) end,
    ?assertEqual({100, 10, 50}, {Count(1), Count(2), Count(3)}),
    %% 0 权重按非零的平均值
    S2 = bgc_channel:schedule([100.0, 300.0, 0.0]),
    C2 = fun(I) -> length([X || X <- tuple_to_list(S2), X =:= I]) end,
    ?assertEqual({33, 100, 67}, {C2(1), C2(2), C2(3)}),
    %% 交错而不是成片：权重相等时前两个不同
    S3 = bgc_channel:schedule([1.0, 1.0]),
    ?assertNotEqual(element(1, S3), element(2, S3)).

service_config_test() ->
    {ok, #{lb := {weighted_round_robin, W}}} =
        bgc_service_config:parse(<<"{\"loadBalancingConfig\": [{\"weighted_round_robin\": {"
                                   "\"enableOobLoadReport\": true, \"oobReportingPeriod\": \"0.5s\","
                                   "\"blackoutPeriod\": \"0s\", \"weightUpdatePeriod\": \"0.01s\","
                                   "\"errorUtilizationPenalty\": 2}}]}">>),
    ?assertEqual(#{enable_oob_load_report => true, oob_reporting_period => 500, blackout_period => 0,
                   weight_expiration_period => 180000, weight_update_period => 100,
                   error_utilization_penalty => 2.0}, W),
    {ok, #{lb := {weighted_round_robin, D}}} =
        bgc_service_config:parse(<<"{\"loadBalancingConfig\": [{\"weighted_round_robin\": {}}]}">>),
    ?assertEqual(bgc_orca:default_config(), D),
    ?assertMatch({error, _}, bgc_service_config:parse(
                               <<"{\"loadBalancingConfig\": [{\"weighted_round_robin\": "
                                 "{\"errorUtilizationPenalty\": -1}}]}">>)),
    ?assertEqual(bgc_lb_weighted_round_robin, bgc_lb:module(weighted_round_robin)).

policy_test() ->
    St = bgc_lb_weighted_round_robin:init(#{shuffle => false}),
    ?assertEqual(per_call, bgc_lb_weighted_round_robin:orca(St)),
    ?assertEqual(1000, bgc_lb_weighted_round_robin:update_period(St)),
    St2 = bgc_lb_weighted_round_robin:init(#{enable_oob_load_report => true, oob_reporting_period => 50}),
    ?assertEqual({oob, 50}, bgc_lb_weighted_round_robin:orca(St2)),
    {[], St3} = bgc_lb_weighted_round_robin:update([], St),
    {[{connect, p}], _} = bgc_lb_weighted_round_robin:exit_idle([{p, idle}], St3),
    ?assertEqual([0.0], bgc_lb_weighted_round_robin:weights([{self(), cnt()}], St)).

%% 后端给的值不可信：极大、极小、负数、非有限值都不能让调用 / subchannel / channel 崩
untrusted_values_test() ->
    Cfg = (bgc_orca:default_config())#{blackout_period => 0},
    Now = erlang:system_time(millisecond),
    W = fun(Rep) -> C = cnt(), ok = bgc_orca:record(C, Rep), bgc_orca:weight(C, Cfg, Now + 1) end,
    %% 1e13 以上 ×1e6 存整数会溢出 counters
    ?assert(W(#{cpu_utilization => 0.5, rps_fractional => 1.0e20}) > 1.0e19),
    %% 负 eps 曾让分母为 0
    ?assertEqual(2.0, W(#{application_utilization => 0.5, rps_fractional => 1.0, eps => -0.5})),
    %% 极小的 utilization 不再舍成 0
    ?assert(W(#{cpu_utilization => 1.0e-9, rps_fractional => 1.0}) > 1.0e8),
    %% 非有限值（解码后是原子）：忽略
    ?assertEqual(0.0, W(#{cpu_utilization => infinity, rps_fractional => 1.0})),
    ?assertEqual(0.0, W(#{cpu_utilization => 0.5, rps_fractional => nan})).

%% 权重不变时调度表不变（publish 才不会每次都替换 persistent_term）
schedule_stable_test() ->
    ?assertEqual(bgc_channel:schedule([1.0, 3.0, 2.0]), bgc_channel:schedule([1.0, 3.0, 2.0])).
