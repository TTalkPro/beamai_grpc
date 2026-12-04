-module(bgc_SUITE).
-moduledoc """
客户端（M9）与本仓服务端（M8）互通：四种调用方式、错误、deadline、取消、压缩、上限、拦截器、
背压、连接失败与重连、wait-for-ready、pick_first、TLS、非 gRPC 的 HTTP 响应（M9-08）。
proto 在 `init_per_suite` 里生成（含客户端桩 `bgctest_echo_client`），服务实现见 `bgc_test_impl`。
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
    [{group, calls}, {group, errors}, {group, features}, {group, flow}, {group, connectivity}, {group, dns},
     {group, binlog}, {group, channelz}, {group, orca}].

groups() ->
    [{calls, [], [unary, unary_metadata, json_codec, server_stream, server_stream_empty, client_stream,
                  bidi, bidi_server_error, unary_via_stream]},
     {errors, [], [error_details, throw_and_crash, unimplemented, unknown_service, http_status,
                   unknown_channel, not_owner, bad_metadata]},
     {features, [], [deadline, deadline_before_start, cancel, compression_request, compression_response,
                     max_recv, max_send, interceptors, stream_interceptor_hooks, telemetry]},
     {flow, [], [recv_backpressure, large_client_stream, send_backpressure, send_backpressure_deadline]},
     {connectivity, [], [channel_state, unavailable_no_server, wait_for_ready, wait_for_ready_deadline,
                         reconnect, connection_lost, pick_first_fallback, stop_channel, tls]},
     {dns, [], [dns_authority, dns_txt_disabled_by_default, dns_txt_config, dns_txt_updates]},
     {binlog, [], [binlog_unary, binlog_trailers_only, binlog_stream_cancel, binlog_filter, binlog_bad_option]},
     {channelz, [], [channelz_tree, channelz_lookup_errors]},
     {orca, [], [orca_per_call, orca_oob_service, wrr_per_call, wrr_oob, wrr_oob_unimplemented]}].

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
    persistent_term:put({bgc_test, owner}, self()),
    {ok, _} = beamai_grpc_server:start(bgc_suite, #{port => 0, services => ?SERVICES}),
    [{port, beamai_grpc_server:port(bgc_suite)} | Config].

end_per_suite(_Config) ->
    _ = beamai_grpc_server:stop(bgc_suite),
    persistent_term:erase({bgc_test, owner}),
    ok.

init_per_testcase(Case, Config) ->
    persistent_term:put({bgc_test, owner}, self()),
    case lists:member(Case, [unavailable_no_server, wait_for_ready, wait_for_ready_deadline, reconnect,
                             connection_lost, pick_first_fallback, compression_response, tls, http_status,
                             binlog_unary, binlog_trailers_only, binlog_stream_cancel, binlog_filter,
                             binlog_bad_option, channelz_tree, channelz_lookup_errors,
                             orca_per_call, orca_oob_service, wrr_per_call, wrr_oob,
                             send_backpressure, send_backpressure_deadline,
                             wrr_oob_unimplemented]) of
        true -> Config;   %% 自己起 channel / server
        false ->
            {ok, _} = beamai_grpc_client:start_channel(Case, {"localhost", ?config(port, Config)}, opts(Case)),
            [{ch, Case} | Config]
    end.

end_per_testcase(Case, _Config) ->
    _ = beamai_grpc_client:stop_channel(Case),
    _ = beamai_grpc_server:stop(Case),
    %% ORCA 的负载均衡用例另起两个后端
    [_ = beamai_grpc_server:stop(list_to_atom(atom_to_list(Case) ++ Sfx)) || Sfx <- ["_a", "_b"]],
    ok.

opts(compression_request) -> #{compression => <<"gzip">>};
opts(max_recv) -> #{max_recv_message_size => 100};
opts(max_send) -> #{max_send_message_size => 10};
opts(interceptors) ->
    Owner = self(),
    I = fun(Tag) ->
                fun(Req, Ctx, #{method := M}, Next) ->
                        Owner ! {intercept, Tag, M},
                        Ctx1 = Ctx#{metadata := maps:get(metadata, Ctx) ++ [{<<"x-", Tag/binary>>, Tag}]},
                        case Next(Req#{text => <<(maps:get(text, Req))/binary, Tag/binary>>}, Ctx1) of
                            {ok, R, Md} -> {ok, R#{text => <<(maps:get(text, R))/binary, ">", Tag/binary>>}, Md};
                            Other -> Other
                        end
                end
        end,
    #{unary_interceptors => [I(<<"a">>), I(<<"b">>)]};
opts(stream_interceptor_hooks) ->
    Hook = fun(S, Ctx, _Info, Next) ->
                   Next(bgc:add_hooks(S, #{on_send => fun(M) -> M#{n => maps:get(n, M, 0) + 100} end,
                                           on_recv => fun(M) -> M#{text => <<"hooked">>} end}),
                        Ctx)
           end,
    #{stream_interceptors => [Hook]};
opts(_) -> #{}.

ch(Config) -> ?config(ch, Config).

def(Method) ->
    #{service => <<"bgctest.Echo">>, name => Method, path => <<"/bgctest.Echo/", Method/binary>>,
      input => 'bgctest.Msg', output => 'bgctest.Msg', input_stream => false, output_stream => false,
      idempotency => 'IDEMPOTENCY_UNKNOWN', pb_module => bgctest_pb}.

free_port() ->
    {ok, L} = gen_tcp:listen(0, [{reuseaddr, true}]),
    {ok, P} = inet:port(L),
    gen_tcp:close(L),
    P.

wait_handler() ->
    receive {handler, P} -> P after 5000 -> ct:fail(no_handler) end.

%%--------------------------------------------------------------------
%% calls

unary(Config) ->
    {ok, Resp, #{headers := Hs, trailers := Ts}} = ?C:unary(ch(Config), #{text => <<"hi">>, n => 7}),
    ?assertMatch(#{text := <<"hi">>, n := 7}, Resp),
    ?assert(is_list(Hs)),
    ?assertEqual([], Ts).

%% metadata（含 -bin 的二进制值）发出去，服务端放进响应头和 trailers 带回来
unary_metadata(Config) ->
    Md = [{<<"x-a">>, <<"1">>}, {<<"x-bin">>, <<0, 1, 255>>}],
    {ok, _, #{headers := Hs, trailers := Ts}} = ?C:unary(ch(Config), #{text => <<"md">>}, #{metadata => Md}),
    X = fun(L) -> lists:sort([KV || {<<"x-", _/binary>>, _} = KV <- L]) end,
    ?assertEqual(Md, X(Hs)),
    ?assertEqual(Md, X(Ts)).

json_codec(Config) ->
    {ok, Resp, _} = ?C:unary(ch(Config), #{text => <<"j">>, n => 3}, #{codec => bg_codec_json}),
    ?assertMatch(#{text := <<"j">>, n := 3}, Resp).

server_stream(Config) ->
    {ok, S} = ?C:server_stream(ch(Config), #{n => 5}),
    ?assertMatch({headers, _}, bgc:recv(S, 5000)),
    Ns = [begin {ok, #{n := N}} = bgc:recv(S, 5000), N end || _ <- lists:seq(1, 5)],
    ?assertEqual([1, 2, 3, 4, 5], Ns),
    ?assertEqual(eos, bgc:recv(S, 5000)),
    ?assertEqual(eos, bgc:recv(S, 5000)),
    {ok, Ts} = bgc:trailers(S),
    ?assertEqual(<<"5">>, proplists:get_value(<<"x-count">>, Ts)).

%% 没有消息：服务端回 Trailers-Only；没有 headers 事件，headers/2 给 []
server_stream_empty(Config) ->
    {ok, S} = ?C:server_stream(ch(Config), #{n => 0}),
    ?assertEqual({ok, []}, bgc:headers(S, 5000)),
    ?assertEqual(eos, bgc:recv(S, 5000)),
    ?assertMatch({ok, [{<<"x-count">>, <<"0">>}]}, bgc:trailers(S)).

client_stream(Config) ->
    {ok, S} = ?C:client_stream(ch(Config)),
    [ok = bgc:send(S, #{text => T, n => N}) || {T, N} <- [{<<"a">>, 1}, {<<"b">>, 2}, {<<"c">>, 3}]],
    ok = bgc:close_send(S),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{text := <<"abc">>, n := 6}], []}, bgc:recv_all(S, 5000)),
    ?assertEqual({error, closed}, bgc:send(S, #{})).

bidi(Config) ->
    {ok, S} = ?C:bidi(ch(Config)),
    {ok, Hs} = bgc:headers(S, 5000),
    ?assertEqual(<<"1">>, proplists:get_value(<<"x-bidi">>, Hs)),
    Echo = fun(I) -> ok = bgc:send(S, #{n => I}), {ok, #{n := N}} = bgc:recv(S, 5000), N end,
    ?assertEqual([1, 2, 3], [Echo(I) || I <- [1, 2, 3]]),
    ok = bgc:close_send(S),
    ?assertEqual(eos, bgc:recv(S, 5000)).

%% 服务端在客户端还没关发送方向时结束：拿到它的状态；之后 send 返回同一个错误
bidi_server_error(Config) ->
    {ok, S} = ?C:bidi(ch(Config)),
    ok = bgc:send(S, #{text => <<"stop">>}),
    ?assertMatch({headers, _}, bgc:recv(S, 5000)),
    {error, E} = bgc:recv(S, 5000),
    ?assertMatch(#{status := cancelled, message := <<"client asked to stop">>}, E),
    ?assertEqual({error, E}, bgc:send(S, #{})).

%% unary 方法也能用流 API
unary_via_stream(Config) ->
    {ok, S} = bgc:stream(ch(Config), def(<<"Unary">>), #{}),
    ok = bgc:send(S, #{text => <<"s">>}),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{text := <<"s">>}], _}, bgc:recv_all(S, 5000)).

%%--------------------------------------------------------------------
%% errors

error_details(Config) ->
    {error, E} = ?C:unary(ch(Config), #{text => <<"error">>}),
    ?assertMatch(#{status := invalid_argument, message := <<"bad text">>, details := [_]}, E),
    [D] = maps:get(details, E),
    ?assertMatch({ok, 'google.rpc.BadRequest', _}, bg_error:unpack(D)).

throw_and_crash(Config) ->
    ?assertMatch({error, #{status := permission_denied, message := <<"nope">>}},
                 ?C:unary(ch(Config), #{text => <<"throw">>})),
    {error, E} = ?C:unary(ch(Config), #{text => <<"crash">>}),
    ?assertMatch(#{status := unknown}, E),
    ?assertEqual(nomatch, binary:match(maps:get(message, E, <<>>), <<"secret">>)).

unimplemented(Config) ->
    ?assertMatch({error, #{status := unimplemented}}, ?C:unimpl(ch(Config), #{})).

unknown_service(Config) ->
    D = (def(<<"X">>))#{path => <<"/no.Such/X">>},
    ?assertMatch({error, #{status := unimplemented}}, bgc:unary(ch(Config), D, #{}, #{})).

%% 对端不是 gRPC：HTTP 状态按规范映射
http_status(_Config) ->
    [begin
         Ref = {bgc_http, Code},
         Dispatch = cowboy_router:compile([{'_', [{'_', bgc_test_http, Code}]}]),
         {ok, _} = cowboy:start_clear(Ref, [{port, 0}], #{env => #{dispatch => Dispatch}, protocols => [http2]}),
         Port = ranch:get_port(Ref),
         {ok, _} = beamai_grpc_client:start_channel(Ref, {"localhost", Port}, #{}),
         try
             {error, E} = ?C:unary(Ref, #{}),
             ?assertEqual(Want, maps:get(status, E)),
             {ok, S} = ?C:server_stream(Ref, #{}),
             ?assertMatch({error, #{status := Want}}, bgc:recv(S, 5000))
         after
             beamai_grpc_client:stop_channel(Ref),
             cowboy:stop_listener(Ref)
         end
     end || {Code, Want} <- [{404, unimplemented}, {503, unavailable}, {401, unauthenticated}, {500, unknown}]].

unknown_channel(_Config) ->
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(no_such_channel, #{})),
    ?assertEqual(shutdown, beamai_grpc_client:state(no_such_channel)).

%% 流句柄只能在创建它的进程里用
not_owner(Config) ->
    {ok, S} = ?C:bidi(ch(Config)),
    Self = self(),
    spawn(fun() -> Self ! {r, catch bgc:recv(S, 100)} end),
    receive {r, R} -> ?assertMatch({'EXIT', {{not_owner, _}, _}}, R) after 2000 -> ct:fail(no_reply) end,
    bgc:cancel(S).

bad_metadata(Config) ->
    ?assertMatch({error, #{status := internal}},
                 ?C:unary(ch(Config), #{}, #{metadata => [{<<"Bad Key">>, <<"v">>}]})),
    ?assertMatch({error, #{status := internal}}, ?C:unary(ch(Config), #{}, #{metadata => [{<<"x-a">>, <<"\n">>}]})).

%%--------------------------------------------------------------------
%% features

%% 本地定时器到期：deadline_exceeded；服务端也按 grpc-timeout 结束了 handler
deadline(Config) ->
    T0 = erlang:monotonic_time(millisecond),
    Self = self(),
    spawn_link(fun() -> Self ! {result, ?C:unary(ch(Config), #{text => <<"report">>, n => 5000}, #{timeout => 300})} end),
    Pid = wait_handler(),
    Ref = monitor(process, Pid),
    receive {result, R} -> ?assertMatch({error, #{status := deadline_exceeded}}, R) after 3000 -> ct:fail(no_result) end,
    ?assert(erlang:monotonic_time(millisecond) - T0 < 2000),
    receive {'DOWN', Ref, process, Pid, _} -> ok after 3000 -> ct:fail(handler_alive) end.

deadline_before_start(Config) ->
    ?assertMatch({error, #{status := deadline_exceeded}}, ?C:unary(ch(Config), #{}, #{timeout => 0})),
    ?assertMatch({error, #{status := deadline_exceeded}},
                 ?C:unary(ch(Config), #{}, #{deadline => {abs, erlang:monotonic_time(millisecond) - 1}})),
    %% 两个都给时取早的
    ?assertMatch({error, #{status := deadline_exceeded}},
                 ?C:unary(ch(Config), #{text => <<"sleep:1000">>}, #{timeout => 5000, deadline => 100})).

%% 客户端取消：服务端 handler 被结束；之后 recv 返回 cancelled；邮箱里不留 gun 的消息
cancel(Config) ->
    {ok, S} = ?C:server_stream(ch(Config), #{text => <<"sleep">>, n => 10000}),
    Pid = wait_handler(),
    Ref = monitor(process, Pid),
    {ok, _} = bgc:headers(S, 5000),
    {ok, #{n := 0}} = bgc:recv(S, 5000),
    ok = bgc:cancel(S),
    receive {'DOWN', Ref, process, Pid, _} -> ok after 3000 -> ct:fail(handler_alive) end,
    ?assertMatch({error, #{status := cancelled}}, bgc:recv(S, 100)),
    ok = bgc:cancel(S),
    {messages, Ms} = process_info(self(), messages),
    ?assertEqual([], [M || M <- Ms, element(1, M) =:= gun_data orelse element(1, M) =:= gun_trailers]).

compression_request(Config) ->
    Big = binary:copy(<<"z">>, 10000),
    ?assertMatch({ok, #{blob := Big}, _}, ?C:unary(ch(Config), #{blob => Big})),
    %% 单次调用覆盖成不压缩；单条消息不压缩
    ?assertMatch({ok, _, _}, ?C:unary(ch(Config), #{blob => Big}, #{compression => identity})),
    {ok, S} = ?C:client_stream(ch(Config)),
    ok = bgc:send(S, #{text => <<"a">>, n => 1}, #{compress => false}),
    ok = bgc:send(S, #{text => <<"b">>, n => 1}),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{text := <<"ab">>}], _}, bgc:recv_all(S, 5000)),
    ?assertMatch({error, #{status := internal}}, ?C:unary(ch(Config), #{}, #{compression => <<"snappy">>})).

%% 服务端偏好 gzip：响应压缩，客户端照常解出
compression_response(Config) ->
    {ok, _} = beamai_grpc_server:start(compression_response,
                                       #{port => 0, services => ?SERVICES, compression => [<<"gzip">>]}),
    {ok, _} = beamai_grpc_client:start_channel(compression_response,
                                               {"localhost", beamai_grpc_server:port(compression_response)}, #{}),
    Big = binary:copy(<<"q">>, 10000),
    ?assertMatch({ok, #{blob := Big}, _}, ?C:unary(compression_response, #{blob => Big})),
    _ = Config.

max_recv(Config) ->
    ?assertMatch({error, #{status := resource_exhausted}}, ?C:unary(ch(Config), #{text => <<"big">>, n => 1000})),
    ?assertMatch({ok, _, _}, ?C:unary(ch(Config), #{text => <<"big">>, n => 10})).

max_send(Config) ->
    ?assertMatch({error, #{status := resource_exhausted}}, ?C:unary(ch(Config), #{text => <<"0123456789abc">>})),
    {ok, S} = ?C:client_stream(ch(Config)),
    ?assertMatch({error, #{status := resource_exhausted}}, bgc:send(S, #{text => <<"0123456789abc">>})),
    ?assertMatch({error, #{status := resource_exhausted}}, bgc:recv(S, 1000)),
    ?assertMatch({ok, _, _}, ?C:unary(ch(Config), #{n => 1})).

%% 第一个在最外层；拦截器加的 metadata 发到了服务端
interceptors(Config) ->
    {ok, R, #{headers := Hs}} = ?C:unary(ch(Config), #{text => <<"md">>}),
    ?assertEqual(<<"mdab>b>a">>, maps:get(text, R)),
    receive {intercept, <<"a">>, <<"Unary">>} -> ok after 1000 -> ct:fail(no_a) end,
    receive {intercept, <<"b">>, <<"Unary">>} -> ok after 1000 -> ct:fail(no_b) end,
    _ = Hs.

stream_interceptor_hooks(Config) ->
    {ok, S} = ?C:client_stream(ch(Config)),
    ok = bgc:send(S, #{text => <<"a">>, n => 1}),
    ok = bgc:send(S, #{text => <<"b">>, n => 2}),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{n := 203, text := <<"hooked">>}], _}, bgc:recv_all(S, 5000)).

telemetry(Config) ->
    Self = self(),
    Id = {?MODULE, telemetry},
    ok = telemetry:attach_many(Id, [[beamai_grpc, client, rpc, start], [beamai_grpc, client, rpc, stop]],
                               fun(E, M, Meta, _) -> Self ! {ev, E, M, Meta} end, nil),
    try
        {ok, _, _} = ?C:unary(ch(Config), #{}),
        receive {ev, [beamai_grpc, client, rpc, start], _, #{service := <<"bgctest.Echo">>, method := <<"Unary">>}} -> ok
        after 1000 -> ct:fail(no_start) end,
        receive {ev, [beamai_grpc, client, rpc, stop], #{duration := _}, #{status := ok}} -> ok
        after 1000 -> ct:fail(no_stop) end,
        {error, _} = ?C:unary(ch(Config), #{text => <<"throw">>}),
        receive {ev, [beamai_grpc, client, rpc, stop], _, #{status := permission_denied}} -> ok
        after 1000 -> ct:fail(no_stop_error) end
    after
        telemetry:detach(Id)
    end.

%%--------------------------------------------------------------------
%% flow

%% 调用方不 recv 时服务端被 HTTP/2 流控顶住；之后照常收完
recv_backpressure(Config) ->
    N = 200,
    {ok, S} = ?C:server_stream(ch(Config), #{text => <<"report">>, n => N, blob => binary:copy(<<"y">>, 64 * 1024)}),
    _ = wait_handler(),
    timer:sleep(1000),
    Sent = drain_sent(0),
    {messages, Ms} = process_info(self(), messages),
    Bytes = lists:sum([byte_size(D) || {gun_data, _, _, _, D} <- Ms]),
    ct:pal("client mailbox holds ~b KiB of DATA while not calling recv (server handler handed ~b of ~b "
           "messages to cowboy, which buffers up to 8 MB by default)", [Bytes div 1024, Sent, N]),
    %% 上限 recv_window 1 MiB + HTTP/2 流窗口 1 MiB
    ?assert(Bytes =< 2 * 1048576 + 65536),
    {ok, Msgs, _} = bgc:recv_all(S, 30000),
    ?assertEqual(N, length(Msgs)).

drain_sent(Max) ->
    receive {sent, I} -> drain_sent(max(I, Max)) after 0 -> Max end.

%% 大量发送（经过与 gun 的同步）
large_client_stream(Config) ->
    {ok, S} = ?C:client_stream(ch(Config)),
    Blob = binary:copy(<<"b">>, 64 * 1024),
    [ok = bgc:send(S, #{n => 1, blob => Blob}) || _ <- lists:seq(1, 100)],
    ok = bgc:close_send(S),
    ?assertMatch({ok, [#{n := 100}], _}, bgc:recv_all(S, 30000)).

%% 发送背压（gun 的 stream_info 给出 local_buffer_size 时）：服务端 handler 不读、扣着窗口，
%% send 就停在那里等，而不是把数据都堆进 gun
send_bp_setup(Case) ->
    {ok, _} = beamai_grpc_server:start(Case, #{port => 0, services => ?SERVICES,
                                               max_recv_window => 65536, max_pending => 65536}),
    {ok, _} = beamai_grpc_client:start_channel(Case, {"localhost", beamai_grpc_server:port(Case)},
                                               #{send_buffer => 65536}),
    %% 探测 gun：stream_info 有没有 local_buffer_size（TTalkPro/gun 的补丁）
    {ok, C} = gun:open("localhost", beamai_grpc_server:port(Case), #{protocols => [http2]}),
    try
        {ok, http2} = gun:await_up(C, 5000),
        R = gun:headers(C, <<"POST">>, <<"/bgctest.Echo/ClientStream">>,
                        [{<<"content-type">>, <<"application/grpc">>}, {<<"te">>, <<"trailers">>}]),
        case gun:stream_info(C, R) of
            {ok, #{local_buffer_size := _}} -> ok;
            _ -> {skip, "gun stream_info has no local_buffer_size"}
        end
    after
        gun:close(C)
    end.

send_backpressure(_Config) ->
    case send_bp_setup(send_backpressure) of
        ok -> send_backpressure_run();
        Skip -> Skip
    end.

send_backpressure_run() ->
    Case = send_backpressure,
    {ok, S} = ?C:client_stream(Case),
    ok = bgc:send(S, #{text => <<"noread:1000">>, n => 0}),
    _ = wait_handler(),
    Blob = binary:copy(<<"b">>, 64 * 1024),
    T0 = erlang:monotonic_time(millisecond),
    [ok = bgc:send(S, #{n => 1, blob => Blob}) || _ <- lists:seq(1, 40)],
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ct:pal("40 x 64 KiB sent in ~b ms while the handler slept 1000 ms", [Elapsed]),
    %% 窗口 + 两倍 send_buffer 远小于 2.5 MiB：发送要等 handler 醒来
    ?assert(Elapsed >= 600, Elapsed),
    ok = bgc:close_send(S),
    %% handler 把 noread 那条算作 1
    ?assertMatch({ok, [#{n := 41}], _}, bgc:recv_all(S, 30000)).

%% 等的时候 deadline 到了：不再等，之后的 send 直接报错
send_backpressure_deadline(_Config) ->
    case send_bp_setup(send_backpressure_deadline) of
        ok -> send_backpressure_deadline_run();
        Skip -> Skip
    end.

send_backpressure_deadline_run() ->
    Case = send_backpressure_deadline,
    {ok, S} = ?C:client_stream(Case, #{timeout => 500}),
    ok = bgc:send(S, #{text => <<"noread:3000">>, n => 0}),
    _ = wait_handler(),
    Blob = binary:copy(<<"b">>, 64 * 1024),
    T0 = erlang:monotonic_time(millisecond),
    Rs = [bgc:send(S, #{n => 1, blob => Blob}) || _ <- lists:seq(1, 40)],
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ?assert(Elapsed < 2000, Elapsed),
    ?assertMatch({error, #{status := deadline_exceeded}}, lists:last(Rs)),
    ?assertMatch({error, #{status := deadline_exceeded}}, bgc:recv_all(S, 1000)).

%%--------------------------------------------------------------------
%% connectivity

channel_state(Config) ->
    ?assertEqual(idle, beamai_grpc_client:state(ch(Config))),
    {ok, _, _} = ?C:unary(ch(Config), #{}),
    ?assertEqual(ready, beamai_grpc_client:state(ch(Config))),
    ?assertEqual({error, already_started}, beamai_grpc_client:start_channel(ch(Config), {"localhost", 1}, #{})).

%% 连不上：不等就绪的调用立刻 unavailable；channel 进 transient_failure
unavailable_no_server(_Config) ->
    {ok, _} = beamai_grpc_client:start_channel(unavailable_no_server, {"localhost", free_port()}, #{}),
    T0 = erlang:monotonic_time(millisecond),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(unavailable_no_server, #{})),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 2000),
    ?assertEqual(transient_failure, beamai_grpc_client:state(unavailable_no_server)),
    ?assertMatch({error, #{status := unavailable}}, ?C:unary(unavailable_no_server, #{})).

%% 等就绪：服务端稍后起来，调用成功（退避用小值，测试不用等 1 s）
wait_for_ready(_Config) ->
    Port = free_port(),
    {ok, _} = beamai_grpc_client:start_channel(wait_for_ready, {"localhost", Port},
                                               #{backoff => #{initial => 100, min_connect_timeout => 1000}}),
    Self = self(),
    spawn_link(fun() -> Self ! {result, ?C:unary(wait_for_ready, #{text => <<"w">>},
                                                #{wait_for_ready => true, timeout => 5000})} end),
    timer:sleep(500),
    {ok, _} = beamai_grpc_server:start(wait_for_ready, #{port => Port, services => ?SERVICES}),
    receive {result, R} -> ?assertMatch({ok, #{text := <<"w">>}, _}, R) after 6000 -> ct:fail(no_result) end.

wait_for_ready_deadline(_Config) ->
    {ok, _} = beamai_grpc_client:start_channel(wait_for_ready_deadline, {"localhost", free_port()}, #{}),
    ?assertMatch({error, #{status := deadline_exceeded}},
                 ?C:unary(wait_for_ready_deadline, #{}, #{wait_for_ready => true, timeout => 300})).

%% 服务端重启：连接断了 channel 回 idle，下一次调用重新连上
reconnect(_Config) ->
    Port = free_port(),
    {ok, _} = beamai_grpc_server:start(reconnect, #{port => Port, services => ?SERVICES}),
    {ok, _} = beamai_grpc_client:start_channel(reconnect, {"localhost", Port}, #{}),
    {ok, _, _} = ?C:unary(reconnect, #{}),
    ok = beamai_grpc_server:stop(reconnect),
    ok = wait_state(reconnect, idle, 3000),
    {ok, _} = beamai_grpc_server:start(reconnect, #{port => Port, services => ?SERVICES}),
    ?assertMatch({ok, _, _}, ?C:unary(reconnect, #{})),
    ?assertEqual(ready, beamai_grpc_client:state(reconnect)).

wait_state(Ch, St, T) when T =< 0 -> {timeout, Ch, St, beamai_grpc_client:state(Ch)};
wait_state(Ch, St, T) ->
    case beamai_grpc_client:state(Ch) of
        St -> ok;
        _ -> timer:sleep(20), wait_state(Ch, St, T - 20)
    end.

%% 进行中的调用遇到连接断开：unavailable
connection_lost(_Config) ->
    {ok, _} = beamai_grpc_server:start(connection_lost, #{port => 0, services => ?SERVICES, shutdown_timeout => 100}),
    {ok, _} = beamai_grpc_client:start_channel(connection_lost,
                                               {"localhost", beamai_grpc_server:port(connection_lost)}, #{}),
    Self = self(),
    spawn_link(fun() -> Self ! {result, ?C:unary(connection_lost, #{text => <<"report">>, n => 5000})} end),
    _ = wait_handler(),
    ok = beamai_grpc_server:stop(connection_lost),
    receive {result, R} -> ?assertMatch({error, #{status := unavailable}}, R) after 5000 -> ct:fail(no_result) end.

%% pick_first：第一个地址连不上，用第二个
pick_first_fallback(Config) ->
    {ok, _} = beamai_grpc_client:start_channel(pick_first_fallback,
                                               [{"localhost", free_port()}, {"localhost", ?config(port, Config)}], #{}),
    ?assertMatch({ok, _, _}, ?C:unary(pick_first_fallback, #{})),
    ?assertEqual(ready, beamai_grpc_client:state(pick_first_fallback)).

%% stop_channel：进行中的调用 unavailable；之后 channel 不存在
stop_channel(Config) ->
    Self = self(),
    spawn_link(fun() -> Self ! {result, ?C:unary(ch(Config), #{text => <<"report">>, n => 5000})} end),
    _ = wait_handler(),
    ok = beamai_grpc_client:stop_channel(ch(Config)),
    receive {result, R} -> ?assertMatch({error, #{status := unavailable}}, R) after 5000 -> ct:fail(no_result) end,
    ?assertEqual(shutdown, beamai_grpc_client:state(ch(Config))),
    ?assertEqual({error, not_found}, beamai_grpc_client:stop_channel(ch(Config))).

tls(_Config) ->
    K = [{digest, sha256}, {key, {namedCurve, secp256r1}}],
    #{server_config := SC} = public_key:pkix_test_data(#{server_chain => #{root => K, intermediates => [], peer => K},
                                                          client_chain => #{root => K, intermediates => [], peer => K}}),
    {ok, _} = beamai_grpc_server:start(tls, #{port => 0, services => ?SERVICES, transport => tls, tls_opts => SC}),
    {ok, _} = beamai_grpc_client:start_channel(tls, {"localhost", beamai_grpc_server:port(tls)},
                                               #{transport => tls, tls_opts => [{verify, verify_none}]}),
    ?assertMatch({ok, #{text := <<"t">>}, _}, ?C:unary(tls, #{text => <<"t">>})).

%%--------------------------------------------------------------------
%% dns：authority 指定 DNS 服务器；TXT 里的 service config（gRFC A2）。用 bgc_fake_dns。

-define(SC_RR(Timeout), #{<<"loadBalancingConfig">> => [#{<<"round_robin">> => #{}}],
                          <<"methodConfig">> => [#{<<"name">> => [#{<<"service">> => <<"bgctest.Echo">>}],
                                                   <<"timeout">> => Timeout}]}).

txt(Choices) -> [["grpc_config=", binary_to_list(iolist_to_binary(json:encode(Choices)))]].

dns_target(Dns, Config) ->
    lists:flatten(io_lib:format("dns://127.0.0.1:~b/svc.test:~b", [bgc_fake_dns:port(Dns), ?config(port, Config)])).

dns_authority(Config) ->
    {ok, Dns} = bgc_fake_dns:start(#{{"svc.test", a} => [{127, 0, 0, 1}]}),
    try
        {ok, _} = beamai_grpc_client:start_channel(dns_auth, dns_target(Dns, Config), #{}),
        ?assertMatch({ok, #{text := <<"hi">>}, _}, ?C:unary(dns_auth, #{text => <<"hi">>}, #{timeout => 5000})),
        ?assert(bgc_fake_dns:queries(Dns, a) >= 1),
        ok = beamai_grpc_client:stop_channel(dns_auth),
        %% authority 只能是 IP
        ?assertEqual(error, bgc_resolver:parse_target("dns://ns.example/svc.test:1")),
        ?assertMatch({ok, bgc_resolver_dns, {"svc.test", 1, [{{0, 0, 0, 0, 0, 0, 0, 1}, 5353}]}},
                     bgc_resolver:parse_target("dns://[::1]:5353/svc.test:1"))
    after
        bgc_fake_dns:stop(Dns)
    end.

dns_txt_disabled_by_default(Config) ->
    {ok, Dns} = bgc_fake_dns:start(#{{"svc.test", a} => [{127, 0, 0, 1}],
                                     {"_grpc_config.svc.test", txt} => txt([#{<<"serviceConfig">> => ?SC_RR(<<"1s">>)}])}),
    try
        {ok, _} = beamai_grpc_client:start_channel(dns_off, dns_target(Dns, Config), #{}),
        {ok, _, _} = ?C:unary(dns_off, #{}, #{timeout => 5000}),
        ?assertEqual(0, bgc_fake_dns:queries(Dns, txt)),
        {ok, #{service_config := SC}} = bgc_channel:config(dns_off),
        ?assertEqual(bgc_service_config:empty(), SC),
        ok = beamai_grpc_client:stop_channel(dns_off)
    after
        bgc_fake_dns:stop(Dns)
    end.

dns_txt_config(Config) ->
    Choices = [#{<<"clientLanguage">> => [<<"go">>], <<"serviceConfig">> => #{}},
               #{<<"clientLanguage">> => [<<"Erlang">>], <<"percentage">> => 100,
                 <<"serviceConfig">> => ?SC_RR(<<"2s">>)}],
    {ok, Dns} = bgc_fake_dns:start(#{{"svc.test", a} => [{127, 0, 0, 1}],
                                     {"_grpc_config.svc.test", txt} => txt(Choices)}),
    try
        {ok, _} = beamai_grpc_client:start_channel(dns_txt, dns_target(Dns, Config), #{dns_service_config => true}),
        ?assertMatch({ok, _, _}, ?C:unary(dns_txt, #{}, #{timeout => 5000})),
        {ok, #{service_config := SC}} = bgc_channel:config(dns_txt),
        ?assertMatch(#{lb := {round_robin, _}, methods := #{{<<"bgctest.Echo">>, '_'} := #{timeout := 2000}}}, SC),
        ok = beamai_grpc_client:stop_channel(dns_txt)
    after
        bgc_fake_dns:stop(Dns)
    end.

%% 定期重新解析时：TXT 变了跟着换；TXT 不合法沿用当前；TXT 没了退回 service_config 选项给的缺省配置
dns_txt_updates(Config) ->
    A = #{{"svc.test", a} => [{127, 0, 0, 1}]},
    {ok, Dns} = bgc_fake_dns:start(A#{{"_grpc_config.svc.test", txt} =>
                                          txt([#{<<"serviceConfig">> => ?SC_RR(<<"2s">>)}])}),
    Default = #{<<"methodConfig">> => [#{<<"name">> => [#{}], <<"timeout">> => <<"9s">>}]},
    Timeout = fun() ->
                      {ok, #{service_config := #{methods := Ms}}} = bgc_channel:config(dns_upd),
                      [T || #{timeout := T} <- maps:values(Ms)]
              end,
    Wait = fun W(Want, 0) -> ?assertEqual(Want, Timeout());
               W(Want, N) -> case Timeout() of Want -> ok; _ -> timer:sleep(50), W(Want, N - 1) end
           end,
    try
        {ok, _} = beamai_grpc_client:start_channel(dns_upd, dns_target(Dns, Config),
                                                   #{dns_service_config => true, service_config => Default,
                                                     resolve_interval => 100, min_resolve_interval => 0}),
        {ok, _, _} = ?C:unary(dns_upd, #{}, #{timeout => 5000}),
        Wait([2000], 40),
        ok = bgc_fake_dns:set(Dns, A#{{"_grpc_config.svc.test", txt} =>
                                          txt([#{<<"serviceConfig">> => ?SC_RR(<<"3s">>)}])}),
        Wait([3000], 40),
        ok = bgc_fake_dns:set(Dns, A#{{"_grpc_config.svc.test", txt} => [["grpc_config=[{\"bogus\": 1}]"]]}),
        N = bgc_fake_dns:queries(Dns, txt),
        WaitQ = fun WQ(0) -> ct:fail(no_requery); WQ(K) -> case bgc_fake_dns:queries(Dns, txt) > N + 1 of
                                                              true -> ok; false -> timer:sleep(50), WQ(K - 1) end end,
        WaitQ(40),
        ?assertEqual([3000], Timeout()),
        ok = bgc_fake_dns:set(Dns, A),
        Wait([9000], 40),
        %% 换配置不影响调用
        ?assertMatch({ok, _, _}, ?C:unary(dns_upd, #{}, #{timeout => 5000})),
        ok = beamai_grpc_client:stop_channel(dns_upd)
    after
        bgc_fake_dns:stop(Dns)
    end.

%%--------------------------------------------------------------------
%% binary logging（designs/binlog.md）：服务端与客户端各自的 sink 把条目发回测试进程

-define(BL_PB, grpc_binlog_v1_binarylog_pb).

binlog_opts(Filter) ->
    Self = self(),
    fun(Who) -> #{filter => Filter, sink => fun(E) -> Self ! {binlog, Who, E} end} end.

%% 起一对按 Filter 记录的服务端 / channel（名字都是 Case），可另加服务端选项
binlog_pair(Case, Filter, SrvOpts) ->
    BL = binlog_opts(Filter),
    {ok, _} = beamai_grpc_server:start(Case, SrvOpts#{port => 0, services => ?SERVICES, binary_log => BL(server)}),
    {ok, _} = beamai_grpc_client:start_channel(Case, {"localhost", beamai_grpc_server:port(Case)},
                                               #{binary_log => BL(client)}),
    Case.

%% 等某一方的条目，直到出现 Last 类型的事件
binlog_entries(Who, Last) -> binlog_entries(Who, Last, []).

binlog_entries(Who, Last, Acc) ->
    receive
        {binlog, Who, Bin} ->
            E = ?BL_PB:decode_msg(Bin, 'grpc.binarylog.v1.GrpcLogEntry'),
            case E of
                #{type := Last} -> lists:reverse([E | Acc]);
                _ -> binlog_entries(Who, Last, [E | Acc])
            end
    after 5000 -> ct:fail({binlog_timeout, Who, [T || #{type := T} <- lists:reverse(Acc)]})
    end.

types(Es) -> [list_to_atom(lists:nthtail(11, atom_to_list(T))) || #{type := T} <- Es].

md(#{payload := {_, #{metadata := #{entry := Es}}}}) -> [{K, V} || #{key := K, value := V} <- Es];
md(_) -> [].

binlog_unary(_Config) ->
    %% 服务端偏好 gzip：响应帧压缩过，记下来的仍是原始消息
    Ch = binlog_pair(binlog_unary, "*", #{compression => [<<"gzip">>]}),
    Big = binary:copy(<<"y">>, 3000),
    Md = [{<<"x-a">>, <<"1">>}, {<<"x-bin">>, <<0, 255>>}],
    {ok, Resp, _} = ?C:unary(Ch, #{text => <<"md">>, blob => Big}, #{metadata => Md, timeout => 5000}),
    Wire = iolist_to_binary(bgctest_pb:encode_msg(Resp, 'bgctest.Msg')),
    Srv = binlog_entries(server, 'EVENT_TYPE_SERVER_TRAILER'),
    Cli = binlog_entries(client, 'EVENT_TYPE_SERVER_TRAILER'),
    Expected = ['CLIENT_HEADER', 'CLIENT_MESSAGE', 'CLIENT_HALF_CLOSE', 'SERVER_HEADER', 'SERVER_MESSAGE',
                'SERVER_TRAILER'],
    ?assertEqual(Expected, types(Srv)),
    ?assertEqual(Expected, types(Cli)),
    [SH, SM, _, SSH, SSM, ST] = Srv,
    [CH, CM, _, CSH, CSM, CT] = Cli,
    %% 两边记的内容一致：方法、metadata、消息字节、状态
    [?assertMatch(#{payload := {client_header, #{method_name := <<"/bgctest.Echo/Unary">>,
                                                 timeout := #{seconds := S}}}} when S =< 5, H)
     || H <- [SH, CH]],
    ?assertEqual(Md, [KV || {<<"x-", _/binary>>, _} = KV <- md(SH)]),
    ?assertEqual(Md, [KV || {<<"x-", _/binary>>, _} = KV <- md(CH)]),
    ?assertEqual([], [K || {<<"grpc-", _/binary>> = K, _} <- md(SH)]),
    %% authority 两边都是 host:port
    [?assertMatch(#{payload := {client_header, #{authority := <<"localhost:", _/binary>>}}}, H) || H <- [SH, CH]],
    ?assertEqual(maps:get(payload, SM), maps:get(payload, CM)),
    ?assertEqual({message, #{length => byte_size(Wire), data => Wire}}, maps:get(payload, SSM)),
    ?assertEqual(maps:get(payload, SSM), maps:get(payload, CSM)),
    ?assertEqual(md(SSH), md(CSH)),
    ?assertEqual(Md, md(ST)),
    ?assertEqual(Md, [KV || {<<"x-", _/binary>>, _} = KV <- md(CT)]),
    [?assertMatch(#{payload := {trailer, #{status_code := 0}}}, T) || T <- [ST, CT]],
    %% peer：服务端记在 CLIENT_HEADER，客户端记在 SERVER_HEADER
    ?assertMatch(#{peer := #{ip_port := _}}, SH),
    ?assertMatch(#{peer := #{ip_port := _}}, CSH),
    ?assertEqual([], [x || E <- [CH, SSH, ST, CT], is_map_key(peer, E)]),
    %% 每边一个 call_id，序号连续；logger 正确
    [?assertEqual([1, 2, 3, 4, 5, 6], [N || #{sequence_id_within_call := N} <- Es]) || Es <- [Srv, Cli]],
    [?assertEqual(1, length(lists:usort([I || #{call_id := I} <- Es]))) || Es <- [Srv, Cli]],
    ?assert(lists:all(fun(#{logger := L}) -> L =:= 'LOGGER_SERVER' end, Srv)),
    ?assert(lists:all(fun(#{logger := L}) -> L =:= 'LOGGER_CLIENT' end, Cli)),
    %% 失败的调用：状态码、消息与 status details 原样记下
    {error, _} = ?C:unary(Ch, #{text => <<"error">>}),
    [#{payload := {trailer, T1}}] = lists:nthtail(3, binlog_entries(server, 'EVENT_TYPE_SERVER_TRAILER')),
    [#{payload := {trailer, T2}}] = lists:nthtail(3, binlog_entries(client, 'EVENT_TYPE_SERVER_TRAILER')),
    ?assertMatch(#{status_code := 3, status_message := <<"bad text">>, status_details := <<_, _/binary>>}, T1),
    ?assertEqual(maps:with([status_code, status_message, status_details], T1),
                 maps:with([status_code, status_message, status_details], T2)).

%% 没有消息的 server streaming：服务端回 Trailers-Only，没有 SERVER_HEADER；客户端的 peer 记在 trailer 上
binlog_trailers_only(_Config) ->
    Ch = binlog_pair(binlog_trailers_only, "*", #{}),
    {ok, S} = ?C:server_stream(Ch, #{n => 0}),
    ?assertEqual(eos, bgc:recv(S, 5000)),
    Expected = ['CLIENT_HEADER', 'CLIENT_MESSAGE', 'CLIENT_HALF_CLOSE', 'SERVER_TRAILER'],
    ?assertEqual(Expected, types(binlog_entries(server, 'EVENT_TYPE_SERVER_TRAILER'))),
    Cli = binlog_entries(client, 'EVENT_TYPE_SERVER_TRAILER'),
    ?assertEqual(Expected, types(Cli)),
    CT = lists:last(Cli),
    ?assertMatch(#{peer := #{type := 'TYPE_IPV4', ip_port := _}}, CT),
    ?assertNotMatch(#{timeout := _}, element(2, maps:get(payload, hd(Cli)))),
    ?assertEqual([{<<"x-count">>, <<"0">>}], md(CT)).

%% 客户端取消：客户端记 CANCEL（不再记 trailer），服务端看到 RST_STREAM 记 CANCEL
binlog_stream_cancel(_Config) ->
    Ch = binlog_pair(binlog_stream_cancel, "*{h}", #{}),
    {ok, S} = ?C:server_stream(Ch, #{text => <<"sleep">>, n => 10000}),
    _ = wait_handler(),
    {ok, _} = bgc:headers(S, 5000),
    {ok, _} = bgc:recv(S, 5000),
    ok = bgc:cancel(S),
    Cli = binlog_entries(client, 'EVENT_TYPE_CANCEL'),
    ?assertEqual(['CLIENT_HEADER', 'CLIENT_MESSAGE', 'CLIENT_HALF_CLOSE', 'SERVER_HEADER', 'SERVER_MESSAGE',
                  'CANCEL'], types(Cli)),
    %% {h}：消息只记长度（空消息不算截断）
    [?assertMatch(#{payload := {message, #{data := <<>>, length := L}}, payload_truncated := Tr}
                    when Tr =:= (L > 0), M)
     || #{type := T} = M <- Cli, T =:= 'EVENT_TYPE_CLIENT_MESSAGE' orelse T =:= 'EVENT_TYPE_SERVER_MESSAGE'],
    Srv = binlog_entries(server, 'EVENT_TYPE_CANCEL'),
    ?assertEqual('CANCEL', lists:last(types(Srv))),
    ?assertNot(lists:member('SERVER_TRAILER', types(Srv))),
    receive {binlog, client, _} = Extra -> ct:fail({unexpected, Extra}) after 300 -> ok end.

%% 过滤器：排除的方法两边都不记
binlog_filter(_Config) ->
    Ch = binlog_pair(binlog_filter, "bgctest.Echo/*,-bgctest.Echo/Unary", #{}),
    {ok, _, _} = ?C:unary(Ch, #{text => <<"x">>}),
    receive {binlog, _, _} = M -> ct:fail({unexpected, M}) after 300 -> ok end,
    {ok, S} = ?C:server_stream(Ch, #{n => 1}),
    {ok, _, _} = bgc:recv_all(S, 5000),
    ?assertEqual('SERVER_TRAILER', lists:last(types(binlog_entries(server, 'EVENT_TYPE_SERVER_TRAILER')))),
    ?assertEqual('SERVER_TRAILER', lists:last(types(binlog_entries(client, 'EVENT_TYPE_SERVER_TRAILER')))).

binlog_bad_option(_Config) ->
    Bad = #{filter => "*,*", sink => fun(_) -> ok end},
    ?assertEqual({error, {bad_option, binary_log, Bad}},
                 beamai_grpc_server:start(binlog_bad_option, #{port => 0, services => ?SERVICES, binary_log => Bad})),
    %% channel 选项写错时 start_channel 抛错（与 service_config 写错相同）
    ?assertError({bad_option, binary_log, Bad},
                 beamai_grpc_client:start_channel(binlog_bad_option, {"localhost", 1}, #{binary_log => Bad})).

%%--------------------------------------------------------------------
%% channelz（designs/channelz.md）：被测的服务端 / channel 不开 channelz 服务，另起一个管理用的服务端
%% 提供 grpc.channelz.v1.Channelz（它看到的是整个节点）

cz_admin(Case) ->
    Admin = list_to_atom(atom_to_list(Case) ++ "_admin"),
    {ok, _} = beamai_grpc_server:start(Admin, #{port => 0, services => #{}, channelz => true}),
    {ok, _} = beamai_grpc_client:start_channel(Admin, {"localhost", beamai_grpc_server:port(Admin)}, #{}),
    Admin.

cz_stop(Admin) ->
    _ = beamai_grpc_client:stop_channel(Admin),
    _ = beamai_grpc_server:stop(Admin).

cz(Admin, Method, Req) ->
    Short = lists:nthtail(3, Method),   % "Get..." → 输入 / 输出消息名
    Def = #{service => <<"grpc.channelz.v1.Channelz">>, name => list_to_binary(Method),
            path => list_to_binary("/grpc.channelz.v1.Channelz/" ++ Method),
            input => list_to_atom("grpc.channelz.v1.Get" ++ Short ++ "Request"),
            output => list_to_atom("grpc.channelz.v1.Get" ++ Short ++ "Response"),
            input_stream => false, output_stream => false, idempotency => 'IDEMPOTENCY_UNKNOWN',
            pb_module => grpc_channelz_v1_channelz_pb},
    case bgc:unary(Admin, Def, Req, #{timeout => 5000}) of
        {ok, Resp, _} -> {ok, Resp};
        {error, _} = E -> E
    end.

by_name(Name, Items) ->
    N = atom_to_binary(Name),
    case [I || #{ref := #{name := N1}} = I <- Items, N1 =:= N] of
        [I] -> I;
        Other -> ct:fail({by_name, Name, Other})
    end.

%% 计数是在调用结束时加的：等到满足条件（服务端的结束可能比客户端拿到结果晚一点）
cz_until(F) -> cz_until(F, 50).
cz_until(F, 0) -> F();
cz_until(F, N) ->
    try F()
    catch error:_ -> timer:sleep(100), cz_until(F, N - 1)
    end.

channelz_tree(_Config) ->
    Admin = cz_admin(channelz_tree),
    try
        {ok, _} = beamai_grpc_server:start(channelz_tree, #{port => 0, services => ?SERVICES}),
        Port = beamai_grpc_server:port(channelz_tree),
        {ok, _} = beamai_grpc_client:start_channel(channelz_tree, {"localhost", Port}, #{}),
        {ok, _, _} = ?C:unary(channelz_tree, #{text => <<"a">>}),
        {ok, _, _} = ?C:unary(channelz_tree, #{text => <<"b">>}),
        {error, _} = ?C:unary(channelz_tree, #{text => <<"error">>}),
        {ok, S} = ?C:server_stream(channelz_tree, #{n => 3}),
        {ok, [_, _, _], _} = bgc:recv_all(S, 5000),
        %% channel：调用计数、状态、trace、subchannel
        Ch = cz_until(fun() ->
                              {ok, #{channel := Chs}} = cz(Admin, "GetTopChannels", #{}),
                              C = by_name(channelz_tree, Chs),
                              #{data := #{calls_started := 4, calls_succeeded := 3, calls_failed := 1}} = C,
                              C
                      end),
        #{ref := #{channel_id := ChId}, data := ChData, subchannel_ref := [#{subchannel_id := SubId}]} = Ch,
        ?assertMatch(#{state := #{state := 'READY'}, last_call_started_timestamp := #{seconds := _},
                       trace := #{creation_timestamp := #{seconds := _}, num_events_logged := NEv}} when NEv >= 2,
                     ChData),
        Descs = [D || #{description := D} <- maps:get(events, maps:get(trace, ChData))],
        ?assert(lists:member(<<"Channel created">>, Descs)),
        ?assert(lists:member(<<"Channel state change to READY">>, Descs)),
        {ok, #{channel := Ch2}} = cz(Admin, "GetChannel", #{channel_id => ChId}),
        ?assertEqual(maps:get(ref, Ch), maps:get(ref, Ch2)),
        %% subchannel：按尝试计；一个连接
        {ok, #{subchannel := Sub}} = cz(Admin, "GetSubchannel", #{subchannel_id => SubId}),
        ?assertMatch(#{data := #{calls_started := 4, calls_succeeded := 3, calls_failed := 1,
                                 state := #{state := 'READY'}, target := <<"localhost:", _/binary>>},
                       socket_ref := [_]}, Sub),
        [#{socket_id := SockId}] = maps:get(socket_ref, Sub),
        {ok, #{socket := Sock}} = cz(Admin, "GetSocket", #{socket_id => SockId}),
        %% socket 上的流按 END_STREAM 算（A14）：失败状态的调用也是正常结束的流
        ?assertMatch(#{data := #{streams_started := 4, streams_succeeded := 4, streams_failed := 0,
                                 messages_sent := 4, messages_received := 5,
                                 last_message_received_timestamp := _},
                       local := #{address := {tcpip_address, _}},
                       remote := #{address := {tcpip_address, #{port := Port}}}}, Sock),
        {ok, #{socket := Summary}} = cz(Admin, "GetSocket", #{socket_id => SockId, summary => true}),
        ?assertNot(is_map_key(remote, Summary)),
        %% server：调用计数、监听、连接
        Srv = cz_until(fun() ->
                               {ok, #{server := Srvs}} = cz(Admin, "GetServers", #{}),
                               V = by_name(channelz_tree, Srvs),
                               #{data := #{calls_started := 4, calls_succeeded := 3, calls_failed := 1}} = V,
                               V
                       end),
        #{ref := #{server_id := SrvId}, listen_socket := [#{socket_id := LId}]} = Srv,
        {ok, #{socket := L}} = cz(Admin, "GetSocket", #{socket_id => LId}),
        ?assertMatch(#{local := #{address := {tcpip_address, #{port := Port}}}}, L),
        {ok, #{socket_ref := [#{socket_id := SSId}], 'end' := true}} =
            cz(Admin, "GetServerSockets", #{server_id => SrvId}),
        {ok, #{socket := SS}} = cz(Admin, "GetSocket", #{socket_id => SSId}),
        %% socket 上的流按 END_STREAM 算（A14）：失败状态的调用也是正常结束的流
        ?assertMatch(#{data := #{streams_started := 4, streams_succeeded := 4, streams_failed := 0,
                                 messages_received := 4, messages_sent := 5},
                       local := #{address := {tcpip_address, #{port := Port}}}}, SS),
        %% 分页：max_results 1 时一页一个，从下一个 id 接着取
        {ok, #{channel := [First], 'end' := false}} = cz(Admin, "GetTopChannels", #{max_results => 1}),
        #{ref := #{channel_id := FirstId}} = First,
        {ok, #{channel := Rest}} = cz(Admin, "GetTopChannels", #{start_channel_id => FirstId + 1}),
        ?assert(lists:all(fun(#{ref := #{channel_id := I}}) -> I > FirstId end, Rest)),
        %% 停掉之后注销
        ok = beamai_grpc_client:stop_channel(channelz_tree),
        ok = beamai_grpc_server:stop(channelz_tree),
        cz_until(fun() ->
                         {error, #{status := not_found}} = cz(Admin, "GetChannel", #{channel_id => ChId}),
                         {error, #{status := not_found}} = cz(Admin, "GetSubchannel", #{subchannel_id => SubId}),
                         {error, #{status := not_found}} = cz(Admin, "GetServer", #{server_id => SrvId}),
                         {error, #{status := not_found}} = cz(Admin, "GetSocket", #{socket_id => SSId})
                 end)
    after
        cz_stop(Admin)
    end.

channelz_lookup_errors(_Config) ->
    Admin = cz_admin(channelz_lookup_errors),
    try
        {ok, #{channel := Chs}} = cz(Admin, "GetTopChannels", #{}),
        #{ref := #{channel_id := ChId}} = by_name(channelz_lookup_errors_admin, Chs),
        ?assertMatch({error, #{status := not_found}}, cz(Admin, "GetChannel", #{channel_id => 999999999})),
        %% 种类不对也是 not_found
        ?assertMatch({error, #{status := not_found}}, cz(Admin, "GetSocket", #{socket_id => ChId})),
        ?assertMatch({error, #{status := not_found}}, cz(Admin, "GetServerSockets", #{server_id => ChId})),
        ?assertError({bad_option, channelz, yes},
                     beamai_grpc_server:child_spec(x, #{services => #{}, channelz => yes}))
    after
        cz_stop(Admin)
    end.

%%--------------------------------------------------------------------
%% ORCA（designs/orca.md）

orca_report(Trailers) ->
    case bgc_orca:load_report(Trailers) of
        {ok, R} -> maps:filter(fun(_, V) -> V /= 0 andalso V =/= #{} end, R);
        none -> none
    end.

%% 每个调用的报告：按服务端记录的值 + 按调用记录的值进 trailer；没开 orca 的服务端不发
orca_per_call(Config) ->
    ok = bgs_orca:clear(orca_per_call),
    ok = bgs_orca:set(orca_per_call, cpu_utilization, 0.5),
    {ok, _} = beamai_grpc_server:start(orca_per_call, #{port => 0, services => ?SERVICES,
                                                        orca => #{recorder => orca_per_call}}),
    {ok, _} = beamai_grpc_client:start_channel(orca_per_call,
                                               {"localhost", beamai_grpc_server:port(orca_per_call)}, #{}),
    {ok, _, #{trailers := T1}} = ?C:unary(orca_per_call, #{text => <<"orca">>}),
    ?assertEqual(#{cpu_utilization => 0.5, rps_fractional => 7.0, request_cost => #{<<"db">> => 3.0},
                   utilization => #{<<"queue">> => 0.25}}, orca_report(T1)),
    {ok, _, #{trailers := T2}} = ?C:unary(orca_per_call, #{text => <<"x">>}),
    ?assertEqual(#{cpu_utilization => 0.5}, orca_report(T2)),
    %% 失败的调用也带
    {error, #{trailers := T3}} = ?C:unary(orca_per_call, #{text => <<"error">>}),
    ?assertEqual(#{cpu_utilization => 0.5}, orca_report(T3)),
    %% 服务端没开 orca：不发（按调用记录的值被丢掉）
    {ok, _} = beamai_grpc_client:start_channel(orca_per_call_plain, {"localhost", ?config(port, Config)}, #{}),
    try
        {ok, _, #{trailers := T4}} = ?C:unary(orca_per_call_plain, #{text => <<"orca">>}),
        ?assertEqual(none, orca_report(T4))
    after
        beamai_grpc_client:stop_channel(orca_per_call_plain)
    end,
    ?assertEqual({error, {bad_option, orca, #{oob => true}}},
                 beamai_grpc_server:start(orca_bad, #{port => 0, services => ?SERVICES, orca => #{oob => true}})),
    ok = bgs_orca:clear(orca_per_call).

orca_def() ->
    #{service => <<"xds.service.orca.v3.OpenRcaService">>, name => <<"StreamCoreMetrics">>,
      path => <<"/xds.service.orca.v3.OpenRcaService/StreamCoreMetrics">>,
      input => 'xds.service.orca.v3.OrcaLoadReportRequest', output => 'xds.data.orca.v3.OrcaLoadReport',
      input_stream => false, output_stream => true, idempotency => 'IDEMPOTENCY_UNKNOWN',
      pb_module => xds_service_orca_v3_orca_pb}.

%% OOB 服务：先发一次，之后按间隔发当前值
orca_oob_service(_Config) ->
    ok = bgs_orca:clear(orca_oob_service),
    ok = bgs_orca:set(orca_oob_service, cpu_utilization, 0.3),
    {ok, _} = beamai_grpc_server:start(orca_oob_service,
                                       #{port => 0, services => ?SERVICES,
                                         orca => #{recorder => orca_oob_service, oob => true, per_call => false,
                                                   min_report_interval => 50}}),
    {ok, _} = beamai_grpc_client:start_channel(orca_oob_service,
                                               {"localhost", beamai_grpc_server:port(orca_oob_service)}, #{}),
    %% per_call => false：trailer 里没有
    {ok, _, #{trailers := T}} = ?C:unary(orca_oob_service, #{text => <<"x">>}),
    ?assertEqual(none, orca_report(T)),
    {ok, S} = bgc:stream(orca_oob_service, orca_def(), #{}),
    ok = bgc:send(S, #{}),
    ok = bgc:close_send(S),
    {ok, _} = bgc:headers(S, 5000),
    T0 = erlang:monotonic_time(millisecond),
    {ok, #{cpu_utilization := 0.3}} = bgc:recv(S, 5000),
    ok = bgs_orca:set(orca_oob_service, cpu_utilization, 0.6),
    Wait = fun W() ->
                   case bgc:recv(S, 5000) of
                       {ok, #{cpu_utilization := 0.6}} -> erlang:monotonic_time(millisecond) - T0;
                       {ok, _} -> W()
                   end
           end,
    Elapsed = Wait(),
    ?assert(Elapsed >= 40, Elapsed),
    ok = bgc:cancel(S),
    ok = bgs_orca:clear(orca_oob_service).

%% 两个后端，A 的权重是 B 的 10 倍（qps 100 / utilization 0.1 对 qps 100 / utilization 1.0）
wrr_backends(Case, Orca) ->
    [begin
         Name = list_to_atom(atom_to_list(Case) ++ Sfx),
         ok = bgs_orca:clear(Name),
         ok = bgs_orca:set(Name, qps, 100),
         ok = bgs_orca:set(Name, cpu_utilization, U),
         {ok, _} = beamai_grpc_server:start(Name, #{port => 0, services => ?SERVICES,
                                                    orca => Orca#{recorder => Name}}),
         {Name, {"localhost", beamai_grpc_server:port(Name)}}
     end || {Sfx, U} <- [{"_a", 0.1}, {"_b", 1.0}]].

wrr_counts(Case, N) ->
    Ns = [begin
              {ok, #{text := Who}, _} = ?C:unary(Case, #{text => <<"whoami">>}),
              binary_to_atom(Who)
          end || _ <- lists:seq(1, N)],
    lists:foldl(fun(W, M) -> maps:update_with(W, fun(C) -> C + 1 end, 1, M) end, #{}, Ns).

wrr_check(Case, Backends) ->
    [{A, _}, {B, _}] = Backends,
    %% 先让两边都报上负载、选择器重算几次
    cz_until(fun() ->
                     _ = wrr_counts(Case, 20),
                     timer:sleep(150),
                     C = wrr_counts(Case, 550),
                     CA = maps:get(A, C, 0),
                     CB = maps:get(B, C, 0),
                     true = CB > 0 andalso CA > 5 * CB,
                     ct:pal("~p: ~p", [Case, C])
             end).

wrr_sc(Extra) ->
    iolist_to_binary(["{\"loadBalancingConfig\": [{\"weighted_round_robin\": {\"blackoutPeriod\": \"0s\", "
                      "\"weightUpdatePeriod\": \"0.1s\"", Extra, "}}]}"]).

wrr_per_call(_Config) ->
    Backends = wrr_backends(wrr_per_call, #{}),
    {ok, _} = beamai_grpc_client:start_channel(wrr_per_call, [Addr || {_, Addr} <- Backends],
                                               #{service_config => wrr_sc("")}),
    wrr_check(wrr_per_call, Backends).

%% OOB：后端只发 OOB（per_call => false），权重只能来自 subchannel 的 OOB 流
wrr_oob(_Config) ->
    Backends = wrr_backends(wrr_oob, #{oob => true, per_call => false, min_report_interval => 50}),
    {ok, _} = beamai_grpc_client:start_channel(wrr_oob, [Addr || {_, Addr} <- Backends],
                                               #{service_config => wrr_sc(", \"enableOobLoadReport\": true, "
                                                                          "\"oobReportingPeriod\": \"0.05s\"")}),
    wrr_check(wrr_oob, Backends).

%% 后端没有 OOB 服务：UNIMPLEMENTED 后不再重开（记 trace），调用照常（退化为轮询）
wrr_oob_unimplemented(_Config) ->
    Backends = wrr_backends(wrr_oob_unimplemented, #{per_call => false}),
    {ok, _} = beamai_grpc_client:start_channel(wrr_oob_unimplemented, [Addr || {_, Addr} <- Backends],
                                               #{service_config => wrr_sc(", \"enableOobLoadReport\": true, "
                                                                          "\"oobReportingPeriod\": \"0.05s\"")}),
    C = wrr_counts(wrr_oob_unimplemented, 100),
    ?assertEqual(100, lists:sum(maps:values(C))),
    ChId = bg_channelz:find(channel, <<"wrr_oob_unimplemented">>),
    cz_until(fun() ->
                     Subs = bg_channelz:children(ChId, subchannel),
                     2 = length(Subs),
                     [true = lists:member(<<"ORCA OOB stream: UNIMPLEMENTED">>,
                                          [D || #{description := D} <- maps:get(events, T)])
                      || #{id := Id} <- Subs, {ok, _, T} <- [bg_channelz:lookup(Id)]]
             end).
