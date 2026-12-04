-module(bgs_orca_tests).
-include_lib("eunit/include/eunit.hrl").

recorder_test_() ->
    {setup,
     fun() ->
             case whereis(bgs_orca) of
                 undefined -> {ok, P} = bgs_orca:start_link(), unlink(P), {started, P};
                 P -> {existing, P}
             end
     end,
     fun({started, P}) -> gen_server:stop(P); (_) -> ok end,
     [fun per_server/0, fun per_call/0]}.

per_server() ->
    R = {?MODULE, rec},
    ok = bgs_orca:clear(R),
    ?assertEqual(#{}, bgs_orca:report(R)),
    ok = bgs_orca:set(R, cpu_utilization, 0.5),
    ok = bgs_orca:set(R, qps, 10),
    ok = bgs_orca:put_utilization(R, "a", 0.1),
    ok = bgs_orca:put_utilization(R, <<"b">>, 0.2),
    ?assertEqual(#{cpu_utilization => 0.5, rps_fractional => 10.0,
                   utilization => #{<<"a">> => 0.1, <<"b">> => 0.2}}, bgs_orca:report(R)),
    ok = bgs_orca:set(R, cpu_utilization, 0.7),
    ok = bgs_orca:delete(R, qps),
    ok = bgs_orca:set_all_utilization(R, #{<<"c">> => 0.3}),
    ?assertEqual(#{cpu_utilization => 0.7, utilization => #{<<"c">> => 0.3}}, bgs_orca:report(R)),
    ok = bgs_orca:delete_utilization(R, <<"c">>),
    ?assertEqual(#{cpu_utilization => 0.7}, bgs_orca:report(R)),
    %% 别的名字互不影响
    ?assertEqual(#{}, bgs_orca:report({?MODULE, other})),
    ?assertError({bad_orca_field, nope}, bgs_orca:set(R, nope, 1)),
    ok = bgs_orca:clear(R),
    ?assertEqual(#{}, bgs_orca:report(R)).

%% 按调用记录的值覆盖同名的按服务端记录的值；map 按键合并
per_call() ->
    R = {?MODULE, rec2},
    ok = bgs_orca:set(R, cpu_utilization, 0.5),
    ok = bgs_orca:set(R, eps, 1),
    ok = bgs_orca:put_utilization(R, <<"a">>, 0.1),
    Self = self(),
    spawn(fun() ->
                  E0 = bgs_orca:add_trailer(#{}, #{status => ok}),
                  ok = bgs_orca:record(cpu_utilization, 0.9),
                  ok = bgs_orca:record_utilization(<<"b">>, 0.2),
                  ok = bgs_orca:record_request_cost("db", 3),
                  ok = bgs_orca:record_named(<<"n">>, 4),
                  Self ! {report, E0, bgs_orca:call_report(R), bgs_orca:call_report(undefined),
                          bgs_orca:add_trailer(#{recorder => R}, #{status => ok, trailers => [{<<"x">>, <<"1">>}]}),
                          bgs_orca:add_trailer(undefined, #{status => ok})}
          end),
    receive
        {report, E0, Merged, CallOnly, E, Off} ->
            ?assertEqual(#{status => ok}, E0),   % 没有任何值：不加 trailer
            ?assertEqual(#{cpu_utilization => 0.9, eps => 1.0,
                           utilization => #{<<"a">> => 0.1, <<"b">> => 0.2},
                           request_cost => #{<<"db">> => 3.0}, named_metrics => #{<<"n">> => 4.0}}, Merged),
            ?assertEqual(#{cpu_utilization => 0.9, utilization => #{<<"b">> => 0.2},
                           request_cost => #{<<"db">> => 3.0}, named_metrics => #{<<"n">> => 4.0}}, CallOnly),
            [{<<"x">>, <<"1">>}, {K, Bin}] = maps:get(trailers, E),
            ?assertEqual(bg_orca:trailer_key(), K),
            {ok, Defaults} = bg_orca:decode(<<>>),
            ?assertEqual({ok, maps:merge(Defaults, Merged)}, bg_orca:decode(Bin)),
            ?assertEqual(#{status => ok}, Off)
    after 2000 -> error(timeout)
    end,
    ok = bgs_orca:clear(R).
