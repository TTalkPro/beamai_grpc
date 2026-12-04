-module(bg_binlog_tests).
-include_lib("eunit/include/eunit.hrl").

-define(PB, grpc_binlog_v1_binarylog_pb).
-define(ENTRY, 'grpc.binarylog.v1.GrpcLogEntry').

filter(F) ->
    {ok, Fl} = bg_binlog:parse_filter(F),
    Fl.

parse_ok_test_() ->
    All = #{h => infinity, m => infinity},
    [?_assertEqual(All, bg_binlog:config(filter("*"), <<"/a.S/M">>)),
     ?_assertEqual(none, bg_binlog:config(filter(""), <<"/a.S/M">>)),
     ?_assertEqual(#{h => 0, m => infinity}, bg_binlog:config(filter("a.S/*{m}"), <<"/a.S/M">>)),
     ?_assertEqual(#{h => 10, m => 0}, bg_binlog:config(filter("a.S/M{h:10}"), <<"a.S/M">>)),
     ?_assertEqual(#{h => 1, m => 2}, bg_binlog:config(filter(<<"a.S/M{h:1;m:2}">>), <<"/a.S/M">>)),
     ?_assertEqual(#{h => infinity, m => infinity}, bg_binlog:config(filter(" a.S/M , b.T/* "), <<"/b.T/X">>))].

%% 方法 > 服务 > *；排除只对那个方法
precedence_test() ->
    F = filter("*{h:1},a.S/*{h:2},a.S/M{h:3},-a.S/X"),
    ?assertEqual(#{h => 3, m => 0}, bg_binlog:config(F, <<"/a.S/M">>)),
    ?assertEqual(#{h => 2, m => 0}, bg_binlog:config(F, <<"/a.S/Other">>)),
    ?assertEqual(#{h => 1, m => 0}, bg_binlog:config(F, <<"/b.T/M">>)),
    ?assertEqual(none, bg_binlog:config(F, <<"/a.S/X">>)).

parse_errors_test_() ->
    [?_assertMatch({error, {bad_filter, _}}, bg_binlog:parse_filter(F))
     || F <- ["*,*", "-*", "-a.S/*", "-a.S/M{h}", "a.S/M,a.S/M", "a.S/*,a.S/*", "a.S", "/M",
              "a.S/M{h:x}", "a.S/M{h:-1}", "a.S/M{m;h}", "a.S/M{x}", "a.S/M{h", "a.S/M{h}x",
              "a S/M", "a.S/M/N"]].

compile_test_() ->
    Sink = fun(_) -> ok end,
    [?_assertMatch({ok, #{sink := _}}, bg_binlog:compile(#{filter => "*", sink => Sink})),
     ?_assertMatch({ok, _}, bg_binlog:compile(#{filter => "*", sink => {bg_binlog_file, x}})),
     ?_assertMatch({error, _}, bg_binlog:compile(#{filter => "*", sink => nope})),
     ?_assertMatch({error, _}, bg_binlog:compile(#{filter => "*,*", sink => Sink})),
     ?_assertMatch({error, _}, bg_binlog:compile(#{filter => "*", sink => Sink, extra => 1})),
     ?_assertMatch({error, _}, bg_binlog:compile(#{filter => "*"})),
     ?_assertEqual(undefined, bg_binlog:new_call(undefined, server, <<"/a.S/M">>)),
     ?_assertEqual(undefined, bg_binlog:message(undefined, client, <<"x">>))].

%% 把 sink 收到的条目解码出来
collect(Filter, F) ->
    Self = self(),
    Ref = make_ref(),
    {ok, B} = bg_binlog:compile(#{filter => Filter, sink => fun(E) -> Self ! {Ref, E} end}),
    F(B),
    entries(Ref).

entries(Ref) ->
    receive {Ref, E} -> [?PB:decode_msg(E, ?ENTRY) | entries(Ref)]
    after 0 -> []
    end.

events_test() ->
    Es = collect("*", fun(B) ->
                              C0 = bg_binlog:new_call(B, server, <<"/a.S/M">>),
                              C1 = bg_binlog:client_header(C0, [{<<"k">>, <<"v">>}, {<<"grpc-x">>, <<"no">>},
                                                                {<<"grpc-trace-bin">>, <<1, 2>>}],
                                                           <<"/a.S/M">>, <<"h:1">>, 1500, {{127, 0, 0, 1}, 9}),
                              C2 = bg_binlog:message(C1, client, [<<"ab">>, <<"c">>]),
                              C3 = bg_binlog:half_close(C2),
                              C4 = bg_binlog:server_header(C3, [{<<"s">>, <<"1">>}], undefined),
                              C5 = bg_binlog:message(C4, server, <<>>),
                              _ = bg_binlog:trailer(C5, not_found, <<"gone">>, <<9>>, [{<<"t">>, <<"2">>}], undefined)
                      end),
    ?assertEqual(['EVENT_TYPE_CLIENT_HEADER', 'EVENT_TYPE_CLIENT_MESSAGE', 'EVENT_TYPE_CLIENT_HALF_CLOSE',
                  'EVENT_TYPE_SERVER_HEADER', 'EVENT_TYPE_SERVER_MESSAGE', 'EVENT_TYPE_SERVER_TRAILER'],
                 [T || #{type := T} <- Es]),
    ?assertEqual([1, 2, 3, 4, 5, 6], [S || #{sequence_id_within_call := S} <- Es]),
    [Id] = lists:usort([I || #{call_id := I} <- Es]),
    ?assert(Id > 0),
    ?assert(lists:all(fun(#{logger := L}) -> L =:= 'LOGGER_SERVER' end, Es)),
    [H, M, _, SH, SM, T] = Es,
    ?assertMatch(#{payload := {client_header, #{method_name := <<"/a.S/M">>, authority := <<"h:1">>,
                                                timeout := #{seconds := 1, nanos := 500000000},
                                                metadata := #{entry := [#{key := <<"k">>, value := <<"v">>},
                                                                        #{key := <<"grpc-trace-bin">>}]}}},
                   peer := #{type := 'TYPE_IPV4', address := <<"127.0.0.1">>, ip_port := 9}}, H),
    ?assertMatch(#{payload := {message, #{length := 3, data := <<"abc">>}}, payload_truncated := false}, M),
    ?assertMatch(#{payload := {server_header, #{metadata := #{entry := [#{key := <<"s">>}]}}}}, SH),
    ?assertNot(is_map_key(peer, SH)),
    ?assertMatch(#{payload := {message, #{length := 0}}}, SM),
    ?assertMatch(#{payload := {trailer, #{status_code := 5, status_message := <<"gone">>, status_details := <<9>>,
                                          metadata := #{entry := [#{key := <<"t">>}]}}}}, T),
    %% 两个调用的 call_id 不同
    [#{call_id := Id2}] = collect("*", fun(B) -> bg_binlog:cancel(bg_binlog:new_call(B, client, <<"/a.S/M">>)) end),
    ?assertNotEqual(Id, Id2).

truncation_test() ->
    Es = collect("a.S/M{h:5;m:2}",
                 fun(B) ->
                         C0 = bg_binlog:new_call(B, client, <<"/a.S/M">>),
                         C1 = bg_binlog:client_header(C0, [{<<"ab">>, <<"c">>}, {<<"d">>, <<"e">>}, {<<"f">>, <<"g">>}],
                                                      <<"/a.S/M">>, undefined, infinity, undefined),
                         C2 = bg_binlog:message(C1, client, <<"xyz">>),
                         _ = bg_binlog:message(C2, server, <<"xy">>)
                 end),
    [H, M1, M2] = Es,
    %% "ab"+"c" = 3，再加 "d"+"e" = 5 正好，"f"+"g" 超了
    ?assertMatch(#{payload_truncated := true, logger := 'LOGGER_CLIENT',
                   payload := {client_header, #{metadata := #{entry := [_, _]}}}}, H),
    {client_header, P} = maps:get(payload, H),
    ?assertNot(is_map_key(timeout, P)),
    ?assertMatch(#{payload_truncated := true, payload := {message, #{length := 3, data := <<"xy">>}}}, M1),
    ?assertMatch(#{payload_truncated := false, payload := {message, #{length := 2, data := <<"xy">>}}}, M2),
    %% {h} 只记 header：消息只剩长度
    [_, M3] = collect("*{h}", fun(B) ->
                                     C = bg_binlog:new_call(B, client, <<"/a.S/M">>),
                                     bg_binlog:message(bg_binlog:half_close(C), client, <<"abc">>)
                             end),
    ?assertMatch(#{payload_truncated := true, payload := {message, #{length := 3, data := <<>>}}}, M3).

%% sink 出错不影响调用
sink_crash_test() ->
    {ok, B} = bg_binlog:compile(#{filter => "*", sink => fun(_) -> error(boom) end}),
    C = bg_binlog:new_call(B, client, <<"/a.S/M">>),
    ?assertNotEqual(undefined, bg_binlog:half_close(C)).

file_sink_test() ->
    Path = filename:join(os:getenv("TMPDIR", "/tmp"), "bg_binlog_test_" ++ os:getpid() ++ ".bin"),
    {ok, Pid} = bg_binlog_file:start_link(bg_binlog_test_file, Path),
    try
        {ok, B} = bg_binlog:compile(#{filter => "*", sink => {bg_binlog_file, bg_binlog_test_file}}),
        C = bg_binlog:new_call(B, client, <<"/a.S/M">>),
        _ = bg_binlog:cancel(bg_binlog:message(C, client, <<"hi">>)),
        ok = bg_binlog_file:sync(bg_binlog_test_file),
        {ok, [E1, E2]} = bg_binlog_file:read(Path),
        ?assertMatch(#{type := 'EVENT_TYPE_CLIENT_MESSAGE'}, ?PB:decode_msg(E1, ?ENTRY)),
        ?assertMatch(#{type := 'EVENT_TYPE_CANCEL', sequence_id_within_call := 2}, ?PB:decode_msg(E2, ?ENTRY))
    after
        unlink(Pid),
        gen_server:stop(Pid),
        file:delete(Path)
    end.
