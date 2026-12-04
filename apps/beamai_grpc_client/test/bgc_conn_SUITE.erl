-module(bgc_conn_SUITE).
-moduledoc """
客户端连接管理（M10-09，designs/grpc-client.md §8 的故障注入）：GOAWAY 与 REFUSED_STREAM 的透明
重试、retryPolicy / pushback / throttling / 提交 / 缓存上限、keepalive（超时断连、有无调用、
too_many_pings 翻倍、空闲连接上的 GOAWAY）、退避间隔、连接被杀后重连、空闲超时、round_robin、dns / unix / 自定义解析器
与重新解析、service config 的 method config。

GOAWAY、RST_STREAM、PING 用脚本化的假服务端 `bgc_fake_h2` 精确注入；其余对本仓服务端。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

-define(PROTO, <<"syntax = \"proto3\"; package bgctest;
message Msg { string text = 1; int32 n = 2; bytes blob = 3; }
service Echo {
  rpc Unary(Msg) returns (Msg);
  rpc ServerStream(Msg) returns (stream Msg);
  rpc ClientStream(stream Msg) returns (Msg);
  rpc Bidi(stream Msg) returns (stream Msg);
  rpc Unimpl(Msg) returns (Msg);
}
">>).
-define(C, bgctest_echo_client).
-define(SERVICES, #{<<"bgctest.Echo">> => #{module => bgc_test_impl, pb => bgctest_pb}}).

all() ->
    [{group, fake}, {group, retry}, {group, hedge}, {group, keepalive}, {group, connectivity},
     {group, naming}, {group, config}].

groups() ->
    [{fake, [], [goaway_transparent_retry, refused_stream_transparent_retry]},
     {retry, [], [retry_until_success, retry_not_retryable, retry_max_attempts, pushback_stop, pushback_delay,
                  retry_committed, retry_throttling, retry_buffer_exceeded, retry_client_stream_replay,
                  retry_deadline_during_backoff]},
     {hedge, [], [hedge_non_fatal_then_success, hedge_wins, hedge_max_attempts, hedge_fatal,
                  hedge_delay_zero, hedge_committed, hedge_throttling, hedge_client_stream_replay,
                  hedge_stream_recv_timeout, hedge_stream_headers, hedge_pushback_stop, hedge_pushback_delay,
                  hedge_send_between_attempts, hedge_buffer_exceeded]},
     {keepalive, [], [keepalive_timeout, keepalive_only_with_calls, keepalive_permit_without_calls,
                      too_many_pings, too_many_pings_idle, calm_without_debug_data, goaway_idle_connection]},
     {connectivity, [], [backoff_intervals, killed_connection_reconnects, idle_timeout, round_robin,
                         goaway_inflight_completes]},
     {naming, [], [dns_target, unix_target, custom_resolver_reresolve, resolve_failure_recovers]},
     {config, [], [method_timeout, method_wait_for_ready, method_max_response, bad_service_config, bad_target]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([beamai_grpc_client, beamai_grpc_server]),
    Dir = ?config(priv_dir, Config),
    File = filename:join(Dir, "bgctest.proto"),
    ok = file:write_file(File, ?PROTO),
    {ok, [#{erl := Erl, grpc := Stubs}]} =
        beamai_protoc:compile_file(File, [{out_erl, Dir}, {include_paths, [Dir]}, {grpc, [client]}]),
    [begin
         {ok, M, B} = compile:file(F, [binary, return_errors]),
         {module, M} = code:load_binary(M, F, B)
     end || F <- [Erl | Stubs]],
    bpb_registry:register(bgctest_pb),
    Config.

end_per_suite(_Config) -> ok.

init_per_testcase(_Case, Config) ->
    persistent_term:put({bgc_test, owner}, self()),
    Config.

end_per_testcase(Case, _Config) ->
    _ = beamai_grpc_client:stop_channel(Case),
    [_ = beamai_grpc_server:stop({Case, I}) || I <- [1, 2]],
    case get(fake) of
        undefined -> ok;
        F -> bgc_fake_h2:stop(F)
    end,
    ok.

%%--------------------------------------------------------------------

server(Case, I) -> server(Case, I, #{}).
server(Case, I, Opts) ->
    {ok, _} = beamai_grpc_server:start({Case, I}, maps:merge(#{port => 0, services => ?SERVICES}, Opts)),
    beamai_grpc_server:port({Case, I}).

fake(Script) -> fake(Script, #{}).
fake(Script, Opts) ->
    {ok, Pid, Port} = bgc_fake_h2:start(self(), Script, Opts),
    put(fake, Pid),
    Port.

msg(M) -> iolist_to_binary(bgctest_pb:encode_msg(M, 'bgctest.Msg')).

channel(Case, Target, Opts) ->
    {ok, _} = beamai_grpc_client:start_channel(Case, Target, Opts),
    Case.

retry_config(Extra) ->
    Policy = maps:merge(#{<<"maxAttempts">> => 3, <<"initialBackoff">> => <<"0.01s">>, <<"maxBackoff">> => <<"0.05s">>,
                          <<"backoffMultiplier">> => 2, <<"retryableStatusCodes">> => [<<"UNAVAILABLE">>]},
                        maps:get(policy, Extra, #{})),
    maps:merge(#{<<"methodConfig">> => [#{<<"name">> => [#{<<"service">> => <<"bgctest.Echo">>}],
                                          <<"retryPolicy">> => Policy}]},
               maps:remove(policy, Extra)).

hedge_config(Extra) ->
    Policy = maps:merge(#{<<"maxAttempts">> => 3, <<"hedgingDelay">> => <<"0.05s">>,
                          <<"nonFatalStatusCodes">> => [<<"UNAVAILABLE">>]},
                        maps:get(policy, Extra, #{})),
    maps:merge(#{<<"methodConfig">> => [#{<<"name">> => [#{<<"service">> => <<"bgctest.Echo">>}],
                                          <<"hedgingPolicy">> => Policy}]},
               maps:remove(policy, Extra)).

%% 收到的请求：[{n, previous-attempts 头, body}]
requests() -> requests([]).
requests(Acc) ->
    receive {fake, request, #{n := N, headers := Hs, body := B}} ->
            requests([{N, proplists:get_value(<<"grpc-previous-rpc-attempts">>, Hs), B} | Acc])
    after 200 -> lists:reverse(Acc)
    end.

free_port() ->
    {ok, L} = gen_tcp:listen(0, [{reuseaddr, true}]),
    {ok, P} = inet:port(L),
    gen_tcp:close(L),
    P.

wait_state(Ch, St, T) when T =< 0 -> {timeout, Ch, St, beamai_grpc_client:state(Ch)};
wait_state(Ch, St, T) ->
    case beamai_grpc_client:state(Ch) of
        St -> ok;
        _ -> timer:sleep(20), wait_state(Ch, St, T - 20)
    end.

entries(Ch) ->
    {ok, #{picker := {Es, _}}} = bgc_channel:lookup(Ch),
    tuple_to_list(Es).

%%--------------------------------------------------------------------
%% fake：透明重试

%% 第一个连接收到请求就 GOAWAY（last-stream-id 0：没处理过）→ 在新连接上重试，不需要 retryPolicy
goaway_transparent_retry(_Config) ->
    Port = fake(fun(#{conn := 1}) -> [{goaway, 0, no_error, <<>>}];
                   (_) -> [{ok, msg(#{text => <<"second">>})}]
                end),
    Ch = channel(goaway_transparent_retry, {"localhost", Port}, #{}),
    ?assertMatch({ok, #{text := <<"second">>}, _}, ?C:unary(Ch, #{text => <<"x">>}, #{timeout => 5000})),
    [{1, undefined, B}, {2, <<"1">>, B}] = requests(),
    ?assertEqual(msg(#{text => <<"x">>}), binary:part(B, 5, byte_size(B) - 5)).

refused_stream_transparent_retry(_Config) ->
    Port = fake(fun(#{n := 1}) -> [{rst, refused_stream}];
                   (_) -> [{ok, msg(#{text => <<"ok">>})}]
                end),
    Ch = channel(refused_stream_transparent_retry, {"localhost", Port}, #{}),
    ?assertMatch({ok, #{text := <<"ok">>}, _}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertMatch([{1, undefined, _}, {2, <<"1">>, _}], requests()).

%%--------------------------------------------------------------------
%% retryPolicy（A6）

retry_until_success(_Config) ->
    Port = fake(fun(#{n := N}) when N < 3 -> [{trailers_only, unavailable, []}];
                   (_) -> [{ok, msg(#{text => <<"third">>})}]
                end),
    Ch = channel(retry_until_success, {"localhost", Port}, #{service_config => retry_config(#{})}),
    ?assertMatch({ok, #{text := <<"third">>}, _}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertMatch([{1, undefined, _}, {2, <<"1">>, _}, {3, <<"2">>, _}], requests()).

retry_not_retryable(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, internal, []}] end),
    Ch = channel(retry_not_retryable, {"localhost", Port}, #{service_config => retry_config(#{})}),
    ?assertMatch({error, #{status := internal}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(1, length(requests())).

retry_max_attempts(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    Ch = channel(retry_max_attempts, {"localhost", Port}, #{service_config => retry_config(#{})}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(3, length(requests())).

%% grpc-retry-pushback-ms 为负：不重试
pushback_stop(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, [{<<"grpc-retry-pushback-ms">>, <<"-1">>}]}] end),
    Ch = channel(pushback_stop, {"localhost", Port}, #{service_config => retry_config(#{})}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(1, length(requests())).

%% pushback 300 ms：第二次请求至少晚 300 ms
pushback_delay(_Config) ->
    Self = self(),
    Port = fake(fun(#{n := 1}) -> Self ! {t, 1, erlang:monotonic_time(millisecond)},
                                  [{trailers_only, unavailable, [{<<"grpc-retry-pushback-ms">>, <<"300">>}]}];
                   (_) -> Self ! {t, 2, erlang:monotonic_time(millisecond)}, [{ok, msg(#{})}]
                end),
    Ch = channel(pushback_delay, {"localhost", Port}, #{service_config => retry_config(#{})}),
    ?assertMatch({ok, _, _}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    receive {t, 1, T1} -> receive {t, 2, T2} -> ?assert(T2 - T1 >= 300) after 0 -> ct:fail(no_t2) end
    after 0 -> ct:fail(no_t1) end.

%% 先收到响应头（已提交）再失败：不重试
retry_committed(_Config) ->
    Port = fake(fun(_) -> [{headers_then, unavailable}] end),
    Ch = channel(retry_committed, {"localhost", Port}, #{service_config => retry_config(#{})}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(1, length(requests())).

%% maxTokens 4：令牌 4 → 每次失败减 1，> 2 才允许重试
retry_throttling(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    SC = retry_config(#{policy => #{<<"maxAttempts">> => 5},
                        <<"retryThrottling">> => #{<<"maxTokens">> => 4, <<"tokenRatio">> => 0.1}}),
    Ch = channel(retry_throttling, {"localhost", Port}, #{service_config => SC}),
    {error, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    ?assertEqual(2, length(requests())),
    {error, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    ?assertEqual(1, length(requests())).

%% 请求超过重试缓存上限：直接提交，不重试
retry_buffer_exceeded(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    Ch = channel(retry_buffer_exceeded, {"localhost", Port},
                 #{service_config => retry_config(#{}), retry_buffer_size => 10}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{text => <<"longer than ten bytes">>},
                                                              #{timeout => 5000})),
    ?assertEqual(1, length(requests())).

%% client streaming 重试：缓存的消息和 END_STREAM 在新的流上重放
retry_client_stream_replay(_Config) ->
    Port = fake(fun(#{n := 1}) -> [{trailers_only, unavailable, []}];
                   (_) -> [{ok, msg(#{text => <<"done">>})}]
                end),
    Ch = channel(retry_client_stream_replay, {"localhost", Port}, #{service_config => retry_config(#{})}),
    {ok, S} = ?C:client_stream(Ch, #{timeout => 5000}),
    ok = bgc:send(S, #{text => <<"a">>}),
    ok = bgc:send(S, #{text => <<"b">>}),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{text := <<"done">>}], _}, bgc:recv_all(S, 5000)),
    [{1, _, B1}, {2, <<"1">>, B2}] = requests(),
    ?assertEqual(B1, B2),
    ?assert(byte_size(B1) > 0).

%% 退避等待中 deadline 到：返回 deadline_exceeded（曾因结果没包 {error, _} 而 case_clause 崩溃）
retry_deadline_during_backoff(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    Ch = channel(retry_deadline_during_backoff, {"localhost", Port},
                 #{service_config => retry_config(#{policy => #{<<"initialBackoff">> => <<"20s">>,
                                                                <<"maxBackoff">> => <<"20s">>}})}),
    ?assertMatch({error, #{status := deadline_exceeded}}, ?C:unary(Ch, #{}, #{timeout => 300})),
    ?assertEqual(1, length(requests())).

%%--------------------------------------------------------------------
%% hedging（A6）

%% 第一次失败（非致命），hedge 成功
hedge_non_fatal_then_success(_Config) ->
    Port = fake(fun(#{n := 1}) -> [{trailers_only, unavailable, []}];
                   (_) -> [{ok, msg(#{text => <<"second">>})}]
                end),
    Ch = channel(hedge_non_fatal_then_success, {"localhost", Port}, #{service_config => hedge_config(#{})}),
    ?assertMatch({ok, #{text := <<"second">>}, _}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertMatch([{1, undefined, _}, {2, <<"1">>, _}], requests()).

%% 第一条一直不回来，hedge 成功：成功的 hedge 结束调用
hedge_wins(_Config) ->
    Port = fake(fun(#{n := 1}) -> [noreply];
                   (_) -> [{ok, msg(#{text => <<"hedge">>})}]
                end),
    Ch = channel(hedge_wins, {"localhost", Port}, #{service_config => hedge_config(#{})}),
    ?assertMatch({ok, #{text := <<"hedge">>}, _}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertMatch([{1, undefined, _}, {2, <<"1">>, _}], requests()).

%% 全都非致命失败：发满 maxAttempts 后返回最后的错误
hedge_max_attempts(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    Ch = channel(hedge_max_attempts, {"localhost", Port}, #{service_config => hedge_config(#{})}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(3, length(requests())).

%% 致命状态：立刻结束，不再发 hedge
hedge_fatal(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, internal, []}] end),
    Ch = channel(hedge_fatal, {"localhost", Port},
                 #{service_config => hedge_config(#{policy => #{<<"hedgingDelay">> => <<"0.2s">>}})}),
    ?assertMatch({error, #{status := internal}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(1, length(requests())).

%% hedgingDelay 0：所有尝试立即发出
hedge_delay_zero(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    Ch = channel(hedge_delay_zero, {"localhost", Port},
                 #{service_config => hedge_config(#{policy => #{<<"hedgingDelay">> => <<"0s">>,
                                                    <<"maxAttempts">> => 3}})}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(3, length(requests())).

%% 先收到响应头（已提交）再失败：不再 hedge，错误直接返回
hedge_committed(_Config) ->
    Port = fake(fun(_) -> [{headers_then, unavailable}] end),
    Ch = channel(hedge_committed, {"localhost", Port}, #{service_config => hedge_config(#{})}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(1, length(requests())).

%% 令牌 4：每次失败减 1，> 2 才允许发新的 hedge
hedge_throttling(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    SC = hedge_config(#{policy => #{<<"maxAttempts">> => 5},
                        <<"retryThrottling">> => #{<<"maxTokens">> => 4, <<"tokenRatio">> => 0.1}}),
    Ch = channel(hedge_throttling, {"localhost", Port}, #{service_config => SC}),
    {error, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    ?assertEqual(2, length(requests())),
    {error, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    ?assertEqual(1, length(requests())).

%% client streaming：hedge 会重放已经发过的消息
hedge_client_stream_replay(_Config) ->
    Port = fake(fun(#{n := 1}) -> [{trailers_only, unavailable, []}];
                   (_) -> [{ok, msg(#{text => <<"done">>})}]
                end),
    Ch = channel(hedge_client_stream_replay, {"localhost", Port},
                 #{service_config => hedge_config(#{})}),
    {ok, S} = ?C:client_stream(Ch, #{timeout => 5000}),
    ok = bgc:send(S, #{text => <<"a">>}),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{text := <<"done">>}], _}, bgc:recv_all(S, 5000)),
    [{1, _, B1}, {2, <<"1">>, B2}] = requests(),
    ?assertEqual(B1, B2).

%%--------------------------------------------------------------------
%% keepalive（A8）

ka(Extra) -> #{keepalive => maps:merge(#{time => 100, timeout => 200, min_time => 50}, Extra)}.

%% 对端不回 PING：超时后关连接，进行中的调用 unavailable
keepalive_timeout(_Config) ->
    Port = fake(fun(_) -> [noreply] end, #{ack_pings => false}),
    Ch = channel(keepalive_timeout, {"localhost", Port}, ka(#{})),
    T0 = erlang:monotonic_time(millisecond),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 2000).

%% 没有进行中的调用时不发 PING
keepalive_only_with_calls(_Config) ->
    Port = fake(fun(_) -> [{ok, msg(#{})}] end),
    Ch = channel(keepalive_only_with_calls, {"localhost", Port}, ka(#{})),
    {ok, _, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    flush_pings(),
    timer:sleep(500),
    ?assertEqual(0, flush_pings()).

keepalive_permit_without_calls(_Config) ->
    Port = fake(fun(_) -> [{ok, msg(#{})}] end),
    Ch = channel(keepalive_permit_without_calls, {"localhost", Port}, ka(#{permit_without_calls => true})),
    {ok, _, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    timer:sleep(500),
    ?assert(flush_pings() >= 2).

flush_pings() -> flush_pings(0).
flush_pings(N) -> receive {fake, ping, _} -> flush_pings(N + 1) after 0 -> N end.

%% 第二个 PING 后对端回 GOAWAY ENHANCE_YOUR_CALM：进行中的调用透明重试，keepalive 间隔翻倍
too_many_pings(_Config) ->
    Port = fake(fun(#{conn := 1}) -> [noreply];
                   (_) -> [{ok, msg(#{text => <<"retried">>})}]
                end,
                #{on_ping => fun(1, 2) -> [{goaway, 0, enhance_your_calm, <<"too_many_pings">>}];
                                (_, _) -> []
                             end}),
    Ch = channel(too_many_pings, {"localhost", Port}, ka(#{timeout => 5000})),
    ?assertMatch({ok, #{text := <<"retried">>}, _}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    [{_, Sub, _}] = entries(Ch),
    ?assertMatch(#{keepalive_time := 200}, bgc_subchannel:info(Sub)).

%% 没有进行中的调用时的 too_many_pings：靠 gun 的 GOAWAY 通知才看得到（gun 不支持时跳过）
too_many_pings_idle(_Config) ->
    case gun_http2:check_options(#{notify_goaway => true}) of
        ok -> idle_ping_penalty();
        _ -> {skip, "gun lacks notify_goaway (patches/gun-2.8.0-notify-goaway.patch)"}
    end.

idle_ping_penalty() ->
    Port = fake(fun(_) -> [{ok, msg(#{})}] end,
                #{on_ping => fun(1, 1) -> [{goaway, 1, enhance_your_calm, <<"too_many_pings">>}];
                                (_, _) -> []
                             end}),
    Ch = channel(too_many_pings_idle, {"localhost", Port}, ka(#{permit_without_calls => true})),
    {ok, _, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    [{_, Sub, _}] = entries(Ch),
    ok = wait_ka(Sub, 200, 2000),
    ok = wait_state(Ch, idle, 2000).

%% ENHANCE_YOUR_CALM 但 debug data 不是 too_many_pings：不翻倍（A8）
calm_without_debug_data(_Config) ->
    Port = fake(fun(_) -> [{ok, msg(#{})}] end,
                #{on_ping => fun(1, 1) -> [{goaway, 1, enhance_your_calm, <<>>}];
                                (_, _) -> []
                             end}),
    Ch = channel(calm_without_debug_data, {"localhost", Port}, ka(#{permit_without_calls => true})),
    {ok, _, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    [{_, Sub, _}] = entries(Ch),
    ok = wait_state(Ch, idle, 2000),
    ?assertMatch(#{keepalive_time := 100}, bgc_subchannel:info(Sub)).

%% 空闲连接上的 GOAWAY：channel 回 idle，之后在新连接上调用（没有剩余流时 gun 收到 GOAWAY 立刻断开，
%% 是通知还是断开先让 subchannel 回 idle 在这里分不出来）
goaway_idle_connection(_Config) ->
    Port = fake(fun(_) -> [{ok, msg(#{})}] end,
                #{on_ping => fun(1, 1) -> [{goaway, 1, no_error, <<>>}];
                                (_, _) -> []
                             end}),
    Ch = channel(goaway_idle_connection, {"localhost", Port}, ka(#{permit_without_calls => true})),
    {ok, _, _} = ?C:unary(Ch, #{}, #{timeout => 5000}),
    [{Conn, _, _}] = entries(Ch),
    ok = wait_state(Ch, idle, 2000),
    ?assertMatch({ok, _, _}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertMatch([{Conn2, _, _}] when Conn2 =/= Conn, entries(Ch)).

wait_ka(Sub, K, T) when T =< 0 -> {timeout, bgc_subchannel:info(Sub), K};
wait_ka(Sub, K, T) ->
    case bgc_subchannel:info(Sub) of
        #{keepalive_time := K} -> ok;
        _ -> timer:sleep(20), wait_ka(Sub, K, T - 20)
    end.

%%--------------------------------------------------------------------
%% connectivity

%% 退避：initial 100 ms、×2、无抖动 → 连接尝试的间隔约 100、200、400 ms
backoff_intervals(_Config) ->
    Self = self(),
    Id = {?MODULE, backoff},
    ok = telemetry:attach(Id, [beamai_grpc, client, subchannel, state_change],
                          fun(_, _, #{to := connecting}, _) -> Self ! {connecting, erlang:monotonic_time(millisecond)};
                             (_, _, _, _) -> ok
                          end, nil),
    try
        Ch = channel(backoff_intervals, {"localhost", free_port()},
                     #{backoff => #{initial => 100, multiplier => 2.0, jitter => 0.0, min_connect_timeout => 1000}}),
        {error, _} = ?C:unary(Ch, #{}, #{timeout => 850, wait_for_ready => true}),
        Ts = collect_connecting([]),
        Gaps = [B - A || {A, B} <- lists:zip(lists:droplast(Ts), tl(Ts))],
        ct:pal("connect attempt gaps: ~p", [Gaps]),
        [G1, G2, G3 | _] = Gaps,
        ?assert(abs(G1 - 100) < 60),
        ?assert(abs(G2 - 200) < 60),
        ?assert(abs(G3 - 400) < 80)
    after
        telemetry:detach(Id)
    end.

collect_connecting(Acc) ->
    receive {connecting, T} -> collect_connecting([T | Acc]) after 300 -> lists:reverse(Acc) end.

%% 杀掉连接：channel 回 idle，下一次调用重连
killed_connection_reconnects(_Config) ->
    Port = server(killed_connection_reconnects, 1),
    Ch = channel(killed_connection_reconnects, {"localhost", Port}, #{}),
    {ok, _, _} = ?C:unary(Ch, #{}),
    [{Conn, _, _}] = entries(Ch),
    exit(Conn, kill),
    ok = wait_state(Ch, idle, 2000),
    ?assertMatch({ok, _, _}, ?C:unary(Ch, #{})),
    [{Conn2, _, _}] = entries(Ch),
    ?assertNotEqual(Conn, Conn2).

%% 空闲超时：没有调用时断开连接回 idle；之后照常调用
idle_timeout(_Config) ->
    Port = server(idle_timeout, 1),
    Ch = channel(idle_timeout, {"localhost", Port}, #{idle_timeout => 200}),
    {ok, _, _} = ?C:unary(Ch, #{}),
    [{Conn, _, _}] = entries(Ch),
    Ref = monitor(process, Conn),
    ok = wait_state(Ch, idle, 2000),
    receive {'DOWN', Ref, process, Conn, _} -> ok after 2000 -> ct:fail(connection_kept) end,
    ?assertMatch({ok, _, _}, ?C:unary(Ch, #{})),
    ?assertEqual(ready, beamai_grpc_client:state(Ch)).

%% round_robin：调用分到两个服务端
round_robin(_Config) ->
    P1 = server(round_robin, 1),
    P2 = server(round_robin, 2),
    Self = self(),
    Id = {?MODULE, rr},
    ok = telemetry:attach(Id, [beamai_grpc, server, rpc, start],
                          fun(_, _, #{server := S}, _) -> Self ! {served, S} end, nil),
    try
        Ch = channel(round_robin, [{"localhost", P1}, {"localhost", P2}], #{lb_policy => round_robin}),
        {ok, _, _} = ?C:unary(Ch, #{}, #{wait_for_ready => true, timeout => 5000}),
        ok = wait_entries(Ch, 2, 2000),
        flush_served(),
        [{ok, _, _} = ?C:unary(Ch, #{}) || _ <- lists:seq(1, 10)],
        Served = served([]),
        ct:pal("served: ~p", [Served]),
        ?assertEqual(5, length([x || {round_robin, 1} <- Served])),
        ?assertEqual(5, length([x || {round_robin, 2} <- Served]))
    after
        telemetry:detach(Id)
    end.

wait_entries(_Ch, _N, T) when T =< 0 -> timeout;
wait_entries(Ch, N, T) ->
    case length(entries(Ch)) of
        N -> ok;
        _ -> timer:sleep(20), wait_entries(Ch, N, T - 20)
    end.

flush_served() -> receive {served, _} -> flush_served() after 100 -> ok end.
served(Acc) -> receive {served, S} -> served([S | Acc]) after 200 -> Acc end.

%% 服务端优雅停机（GOAWAY）：进行中的调用照常完成
goaway_inflight_completes(_Config) ->
    Port = server(goaway_inflight_completes, 1, #{shutdown_timeout => 5000}),
    Ch = channel(goaway_inflight_completes, {"localhost", Port}, #{}),
    Self = self(),
    spawn_link(fun() -> Self ! {result, ?C:unary(Ch, #{text => <<"report">>, n => 500})} end),
    receive {handler, _} -> ok after 5000 -> ct:fail(no_handler) end,
    spawn_link(fun() -> Self ! {stopped, beamai_grpc_server:stop({goaway_inflight_completes, 1})} end),
    receive {result, R} -> ?assertMatch({ok, _, _}, R) after 5000 -> ct:fail(no_result) end,
    %% 等停机做完，免得和 end_per_testcase 的 stop 撞上
    receive {stopped, ok} -> ok after 6000 -> ct:fail(not_stopped) end.

%%--------------------------------------------------------------------
%% naming

dns_target(_Config) ->
    Port = server(dns_target, 1),
    Ch = channel(dns_target, "dns:///localhost:" ++ integer_to_list(Port), #{}),
    ?assertMatch({ok, _, _}, ?C:unary(Ch, #{})).

%% unix socket 路径上限 108 字节，ct 的 priv_dir 太长：用 /tmp 下的短路径，用完删掉
unix_target(_Config) ->
    Path = "/tmp/bgc-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".sock",
    _ = file:delete(Path),
    try
        {ok, _} = beamai_grpc_server:start({unix_target, 1}, #{port => 0, ip => {local, Path}, services => ?SERVICES}),
        Ch = channel(unix_target, "unix:" ++ Path, #{}),
        ?assertMatch({ok, #{text := <<"u">>}, _}, ?C:unary(Ch, #{text => <<"u">>}))
    after
        _ = beamai_grpc_server:stop({unix_target, 1}),
        file:delete(Path)
    end.

%% 自定义解析器：连接断了重新解析，换到新地址
custom_resolver_reresolve(_Config) ->
    ok = bgc_resolver:register("bgctest", bgc_test_resolver),
    P1 = server(custom_resolver_reresolve, 1),
    P2 = server(custom_resolver_reresolve, 2),
    persistent_term:put({bgc_test, addrs}, [{"localhost", P1}]),
    Ch = channel(custom_resolver_reresolve, "bgctest:svc", #{min_resolve_interval => 0}),
    {ok, _, _} = ?C:unary(Ch, #{}),
    receive {resolved, {ok, [{_, P1}]}} -> ok after 1000 -> ct:fail(no_first_resolve) end,
    persistent_term:put({bgc_test, addrs}, [{"localhost", P2}]),
    ok = beamai_grpc_server:stop({custom_resolver_reresolve, 1}),
    receive {resolved, {ok, [{_, P2}]}} -> ok after 3000 -> ct:fail(no_reresolve) end,
    ?assertMatch({ok, _, _}, ?C:unary(Ch, #{}, #{wait_for_ready => true, timeout => 3000})),
    bgc_resolver:unregister("bgctest").

%% 解析失败：transient_failure，等就绪的调用在解析恢复后成功
resolve_failure_recovers(_Config) ->
    ok = bgc_resolver:register("bgctest", bgc_test_resolver),
    Port = server(resolve_failure_recovers, 1),
    persistent_term:put({bgc_test, addrs}, {error, nxdomain}),
    Ch = channel(resolve_failure_recovers, "bgctest:svc", #{backoff => #{initial => 100}}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{})),
    ?assertEqual(transient_failure, beamai_grpc_client:state(Ch)),
    Self = self(),
    spawn_link(fun() -> Self ! {result, ?C:unary(Ch, #{}, #{wait_for_ready => true, timeout => 5000})} end),
    timer:sleep(200),
    persistent_term:put({bgc_test, addrs}, [{"localhost", Port}]),
    receive {result, R} -> ?assertMatch({ok, _, _}, R) after 6000 -> ct:fail(no_result) end,
    bgc_resolver:unregister("bgctest").

%%--------------------------------------------------------------------
%% service config 的 method config

sc_method(Fields) ->
    #{<<"methodConfig">> => [maps:merge(#{<<"name">> => [#{<<"service">> => <<"bgctest.Echo">>,
                                                             <<"method">> => <<"Unary">>}]}, Fields)]}.

method_timeout(_Config) ->
    Port = server(method_timeout, 1),
    Ch = channel(method_timeout, {"localhost", Port}, #{service_config => sc_method(#{<<"timeout">> => <<"0.2s">>})}),
    ?assertMatch({error, #{status := deadline_exceeded}}, ?C:unary(Ch, #{text => <<"sleep:2000">>})),
    %% 调用参数更早时以调用参数为准；别的方法不受影响
    ?assertMatch({ok, _, _}, ?C:unary(Ch, #{text => <<"sleep:50">>})),
    {ok, S} = ?C:server_stream(Ch, #{n => 1}),
    ?assertMatch({ok, [_], _}, bgc:recv_all(S, 5000)).

%% service config 里 waitForReady：连不上时等到 deadline 而不是立刻 unavailable
method_wait_for_ready(_Config) ->
    Ch = channel(method_wait_for_ready, {"localhost", free_port()},
                 #{service_config => sc_method(#{<<"waitForReady">> => true})}),
    ?assertMatch({error, #{status := deadline_exceeded}}, ?C:unary(Ch, #{}, #{timeout => 300})),
    %% 调用参数显式给 false 时覆盖
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 300, wait_for_ready => false})).

method_max_response(_Config) ->
    Port = server(method_max_response, 1),
    Ch = channel(method_max_response, {"localhost", Port},
                 #{service_config => sc_method(#{<<"maxResponseMessageBytes">> => 50})}),
    ?assertMatch({error, #{status := resource_exhausted}}, ?C:unary(Ch, #{text => <<"big">>, n => 100})),
    ?assertMatch({ok, _, _}, ?C:unary(Ch, #{text => <<"big">>, n => 10})).

bad_service_config(_Config) ->
    ?assertMatch({error, {bad_service_config, _}},
                 beamai_grpc_client:start_channel(bad_service_config, {"localhost", 1},
                                                  #{service_config => <<"{\"methodConfig\":[{\"timeout\":\"x\"}]}">>})),
    ?assertEqual(shutdown, beamai_grpc_client:state(bad_service_config)).

bad_target(_Config) ->
    ?assertMatch({error, {bad_target, _}}, beamai_grpc_client:start_channel(bad_target, "ipv4:nope:1", #{})),
    ?assertMatch({error, {bad_target, _}}, beamai_grpc_client:start_channel(bad_target, 42, #{})).

%% streaming：非致命失败在一次超时的 recv 里处理掉，状态也要留住；之后全部失败时返回最后的错误
hedge_stream_recv_timeout(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    Ch = channel(hedge_stream_recv_timeout, {"localhost", Port},
                 #{service_config => hedge_config(#{policy => #{<<"hedgingDelay">> => <<"0.2s">>}})}),
    {ok, S} = ?C:server_stream(Ch, #{n => 1}, #{timeout => 5000}),
    ?assertEqual({error, timeout}, bgc:recv(S, 100)),
    ?assertMatch({error, #{status := unavailable}}, bgc:recv(S, 3000)),
    ?assertEqual(3, length(requests())).

%% headers/2 同样（headers_loop 只读进程字典）
hedge_stream_headers(_Config) ->
    Port = fake(fun(_) -> [{trailers_only, unavailable, []}] end),
    Ch = channel(hedge_stream_headers, {"localhost", Port},
                 #{service_config => hedge_config(#{policy => #{<<"hedgingDelay">> => <<"0.2s">>}})}),
    {ok, S} = ?C:server_stream(Ch, #{n => 1}, #{timeout => 5000}),
    ?assertMatch({error, #{status := unavailable}}, bgc:headers(S, 3000)),
    ?assertEqual(3, length(requests())).

%% pushback 负数：不再发新的 hedge
hedge_pushback_stop(_Config) ->
    Port = fake(fun(#{n := 1}) -> [{trailers_only, unavailable, [{<<"grpc-retry-pushback-ms">>, <<"-1">>}]}];
                   (_) -> [{ok, msg(#{})}]
                end),
    Ch = channel(hedge_pushback_stop, {"localhost", Port},
                 #{service_config => hedge_config(#{policy => #{<<"hedgingDelay">> => <<"0.2s">>}})}),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    ?assertEqual(1, length(requests())).

%% 合法 pushback：下一条 hedge 在 pushback 之后发（不等 hedgingDelay）
hedge_pushback_delay(_Config) ->
    Port = fake(fun(#{n := 1}) -> [{trailers_only, unavailable, [{<<"grpc-retry-pushback-ms">>, <<"100">>}]}];
                   (_) -> [{ok, msg(#{text => <<"hedge">>})}]
                end),
    Ch = channel(hedge_pushback_delay, {"localhost", Port},
                 #{service_config => hedge_config(#{policy => #{<<"hedgingDelay">> => <<"10s">>}})}),
    T0 = erlang:monotonic_time(millisecond),
    ?assertMatch({ok, #{text := <<"hedge">>}, _}, ?C:unary(Ch, #{}, #{timeout => 5000})),
    T = erlang:monotonic_time(millisecond) - T0,
    ?assert(T >= 100 andalso T < 2000),
    ?assertMatch([{1, undefined, _}, {2, <<"1">>, _}], requests()).

%% 前一条非致命失败、下一条 hedge 还没发时 send：写进缓存，由新的 hedge 重放
hedge_send_between_attempts(_Config) ->
    Port = fake(fun(#{n := 1}) -> [{trailers_only, unavailable, []}];
                   (_) -> [{ok, msg(#{text => <<"done">>})}]
                end, #{early => true}),
    Ch = channel(hedge_send_between_attempts, {"localhost", Port},
                 #{service_config => hedge_config(#{policy => #{<<"hedgingDelay">> => <<"0.2s">>}})}),
    {ok, S} = ?C:client_stream(Ch, #{timeout => 5000}),
    ?assertEqual({error, timeout}, bgc:recv(S, 100)),
    ok = bgc:send(S, #{text => <<"a">>}),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{text := <<"done">>}], _}, bgc:recv_all(S, 5000)),
    ?assertMatch([{1, undefined, _}, {2, <<"1">>, _}], requests()).

%% 缓存超限即提交：只留最早的尝试，其余 hedge 取消（取消的流收不到 END_STREAM）
hedge_buffer_exceeded(_Config) ->
    Port = fake(fun(#{n := 1, stream := 1}) -> [{ok, msg(#{text => <<"first">>})}];
                   (_) -> [{ok, msg(#{text => <<"other">>})}]
                end),
    Ch = channel(hedge_buffer_exceeded, {"localhost", Port},
                 #{service_config => hedge_config(#{policy => #{<<"hedgingDelay">> => <<"0s">>}}),
                   retry_buffer_size => 10}),
    {ok, S} = ?C:client_stream(Ch, #{timeout => 5000}),
    %% hedgingDelay 0：等一下让另外两条 hedge 发出去
    ?assertEqual({error, timeout}, bgc:recv(S, 100)),
    ok = bgc:send(S, #{text => <<"longer than ten bytes">>}),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{text := <<"first">>}], _}, bgc:recv_all(S, 5000)),
    ?assertMatch([{1, undefined, _}], requests()).
