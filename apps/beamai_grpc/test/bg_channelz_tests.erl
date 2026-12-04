-module(bg_channelz_tests).
-include_lib("eunit/include/eunit.hrl").

registry_test_() ->
    {setup,
     fun() ->
             case whereis(bg_channelz) of
                 undefined -> {ok, P} = bg_channelz:start_link(), unlink(P), {started, P};
                 P -> {existing, P}
             end
     end,
     fun({started, P}) -> gen_server:stop(P); (_) -> ok end,
     [fun register_lookup/0, fun list_pages/0, fun trace_bounded/0, fun owner_exit/0, fun conversions/0]}.

owner() -> spawn(fun() -> receive stop -> ok end end).

register_lookup() ->
    O = owner(),
    Id = bg_channelz:register(channel, 0, "c1", fun() -> #{target => <<"t">>} end, O),
    ?assert(Id > 0),
    {ok, #{kind := channel, name := <<"c1">>, parent := 0, data := F}, T} = bg_channelz:lookup(Id),
    ?assertEqual(#{target => <<"t">>}, F()),
    ?assertMatch(#{num_events_logged := 0, events := [], creation_timestamp := #{seconds := _}}, T),
    Sub = bg_channelz:register(subchannel, Id, "s", fun() -> #{} end, O),
    ?assert(Sub > Id),
    ?assertMatch([#{id := Sub}], bg_channelz:children(Id, subchannel)),
    ?assertEqual([], bg_channelz:children(Id, socket)),
    ?assertEqual(Id, bg_channelz:find(channel, <<"c1">>)),
    ?assertEqual(0, bg_channelz:find(channel, <<"nope">>)),
    ok = bg_channelz:unregister(Sub),
    _ = sys:get_state(bg_channelz),
    ?assertEqual(error, bg_channelz:lookup(Sub)),
    O ! stop.

list_pages() ->
    O = owner(),
    Ids = [bg_channelz:register(server, 0, integer_to_list(I), fun() -> #{} end, O) || I <- lists:seq(1, 5)],
    Mine = fun(Es) -> [I || #{id := I} <- Es, lists:member(I, Ids)] end,
    [A, B, C | _] = Ids,
    {P1, false} = bg_channelz:list(server, any, A, 2),
    ?assertEqual([A, B], Mine(P1)),
    {P2, _} = bg_channelz:list(server, any, C, 0),
    ?assertEqual(lists:nthtail(2, Ids), Mine(P2)),
    {[], true} = bg_channelz:list(server, any, lists:last(Ids) + 1000, 10),
    O ! stop.

trace_bounded() ->
    O = owner(),
    Id = bg_channelz:register(channel, 0, "t", fun() -> #{} end, O),
    [bg_channelz:trace(Id, info, integer_to_list(I)) || I <- lists:seq(1, 40)],
    bg_channelz:trace(Id, error, "child", {subchannel, 7}),
    _ = sys:get_state(bg_channelz),
    {ok, _, #{num_events_logged := 41, events := Es}} = bg_channelz:lookup(Id),
    ?assertEqual(32, length(Es)),
    ?assertMatch(#{description := <<"10">>, severity := 'CT_INFO'}, hd(Es)),
    ?assertMatch(#{description := <<"child">>, severity := 'CT_ERROR',
                   child_ref := {subchannel_ref, #{subchannel_id := 7}}}, lists:last(Es)),
    ok = bg_channelz:trace(0, info, "ignored"),
    O ! stop.

%% 拥有者退出即注销
owner_exit() ->
    O = owner(),
    Id = bg_channelz:register(socket, 0, "x", fun() -> #{} end, O),
    M = monitor(process, O),
    O ! stop,
    receive {'DOWN', M, _, _, _} -> ok end,
    _ = sys:get_state(bg_channelz),
    ?assertEqual(error, bg_channelz:lookup(Id)).

conversions() ->
    ?assertEqual(#{address => {tcpip_address, #{ip_address => <<127, 0, 0, 1>>, port => 80}}},
                 bg_channelz:address({{127, 0, 0, 1}, 80})),
    ?assertMatch(#{address := {tcpip_address, #{ip_address := <<0:120, 1>>}}},
                 bg_channelz:address({{0, 0, 0, 0, 0, 0, 0, 1}, 1})),
    ?assertEqual(#{address => {uds_address, #{filename => <<"/s">>}}}, bg_channelz:address({local, "/s"})),
    ?assertEqual(undefined, bg_channelz:address(undefined)),
    ?assertEqual(#{seconds => 1, nanos => 5}, bg_channelz:timestamp(1000000005)),
    ?assertEqual(#{state => 'TRANSIENT_FAILURE'}, bg_channelz:state(transient_failure)),
    C = bg_channelz:call_counters(),
    ?assertEqual(#{calls_started => 0, calls_succeeded => 0, calls_failed => 0}, bg_channelz:call_data(C)),
    bg_channelz:call_started(C),
    bg_channelz:call_ended(C, false),
    ?assertMatch(#{calls_started := 1, calls_failed := 1, last_call_started_timestamp := _},
                 bg_channelz:call_data(C)).

%% 没起登记进程时什么都不做
no_registry_test() ->
    case whereis(bg_channelz) of
        undefined ->
            ?assertEqual(0, bg_channelz:register(channel, 0, "x", fun() -> #{} end, self())),
            ?assertEqual(error, bg_channelz:lookup(1)),
            ?assertEqual({[], true}, bg_channelz:list(channel, any, 0, 10)),
            ?assertEqual(ok, bg_channelz:trace(1, info, "x"));
        _ -> ok
    end.
