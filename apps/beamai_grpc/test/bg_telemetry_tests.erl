-module(bg_telemetry_tests).
-include_lib("eunit/include/eunit.hrl").

events_test_() ->
    {setup,
     fun() -> {ok, Apps} = application:ensure_all_started(telemetry), Apps end,
     fun(_Apps) -> ok end,
     fun() ->
             ?assert(bg_telemetry:enabled()),
             Self = self(),
             Id = {?MODULE, erlang:unique_integer()},
             ok = telemetry:attach_many(Id, [[beamai_grpc, server, rpc, start], [beamai_grpc, server, rpc, stop],
                                             [beamai_grpc, client, rpc, exception]],
                                        fun(E, M, Meta, _) -> Self ! {ev, E, M, Meta} end, nil),
             Meta = #{service => <<"s">>, method => <<"m">>},
             T0 = bg_telemetry:start(bg_telemetry:server_rpc(), Meta),
             ok = bg_telemetry:stop(bg_telemetry:server_rpc(), T0, Meta#{status => ok}),
             ok = bg_telemetry:exception(bg_telemetry:client_rpc(), T0, error, boom, [], Meta),
             receive {ev, [beamai_grpc, server, rpc, start], #{monotonic_time := _, system_time := _}, Meta} -> ok
             after 1000 -> error(no_start) end,
             receive {ev, [beamai_grpc, server, rpc, stop], #{duration := D}, #{status := ok}} -> ?assert(D >= 0)
             after 1000 -> error(no_stop) end,
             receive {ev, [beamai_grpc, client, rpc, exception], #{duration := _}, #{kind := error, reason := boom}} -> ok
             after 1000 -> error(no_exception) end,
             telemetry:detach(Id),
             %% handler 崩了不影响调用方
             Id2 = {?MODULE, crash},
             ok = telemetry:attach(Id2, [beamai_grpc, client, connection, state_change],
                                   fun(_, _, _, _) -> error(handler_crash) end, nil),
             ?assertEqual(ok, bg_telemetry:event(bg_telemetry:client_connection() ++ [state_change], #{}, #{})),
             telemetry:detach(Id2),
             ?assertEqual([beamai_grpc, server, message], bg_telemetry:server_message())
     end}.
