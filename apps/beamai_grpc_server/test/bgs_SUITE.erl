-module(bgs_SUITE).
-moduledoc """
服务端（M8）。客户端是裸 gun：直接看 HTTP/2 层面的头、DATA、trailers，逐条验证线上协议
（M8-12）。服务 `bgstest.Echo` 的 proto 在 `init_per_suite` 里生成，实现见 `bgs_test_impl`。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

-define(PROTO, <<"syntax = \"proto3\"; package bgstest;
message Msg { string text = 1; int32 n = 2; bytes blob = 3; }
service Echo {
  rpc Unary(Msg) returns (Msg);
  rpc ServerStream(Msg) returns (stream Msg);
  rpc ClientStream(stream Msg) returns (Msg);
  rpc Bidi(stream Msg) returns (stream Msg);
  rpc Unimpl(Msg) returns (Msg);
}
">>).
-define(T, 'bgstest.Msg').

all() ->
    [{group, protocol}, {group, calls}, {group, errors}, {group, limits}, {group, flow},
     {group, features}, {group, lifecycle}].

groups() ->
    [{protocol, [], [unary_wire, trailers_only_unknown_path, not_post, not_grpc_content_type,
                     missing_te, any_subtype, unknown_subtype, json_subtype, unimplemented_method,
                     no_user_agent_in_response]},
     {calls, [], [server_stream, server_stream_empty, client_stream, bidi, bidi_error,
                  unary_request_count, metadata]},
     {errors, [], [error_with_details, throw_error, crash_does_not_leak, bad_return,
                   error_after_messages]},
     {limits, [], [max_recv_early, max_recv_compressed, max_send, header_size,
                   max_recv_per_method]},
     {flow, [], [recv_backpressure, send_backpressure]},
     {features, [], [deadline, deadline_already_expired, bad_timeout, cancel,
                     compression_request, compression_response, compression_unknown,
                     interceptors, stream_interceptor_hooks, auth, telemetry]},
     {lifecycle, [], [graceful_stop, stop_twice, idle_timeout, tls_alpn, child_spec,
                      max_connection_age, max_connection_age_grace, max_connection_age_stream,
                      bad_options, max_connection_age_goaway_timeout]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([cowboy, gun, telemetry]),
    Dir = ?config(priv_dir, Config),
    ok = file:write_file(filename:join(Dir, "bgstest.proto"), ?PROTO),
    {ok, [#{erl := Erl}]} = beamai_protoc:compile_file(filename:join(Dir, "bgstest.proto"),
                                                       [{out_erl, Dir}, {include_paths, [Dir]}]),
    {ok, Mod, Bin} = compile:file(Erl, [binary, return_errors]),
    {module, Mod} = code:load_binary(Mod, Erl, Bin),
    bpb_registry:register(Mod),
    persistent_term:put({bgs_test, owner}, self()),
    Config.

end_per_suite(_Config) ->
    persistent_term:erase({bgs_test, owner}),
    ok.

init_per_testcase(Case, Config) ->
    persistent_term:put({bgs_test, owner}, self()),
    Opts = maps:merge(#{port => 0, services => #{<<"bgstest.Echo">> => #{module => bgs_test_impl, pb => bgstest_pb}}},
                      opts(Case)),
    {ok, _} = beamai_grpc_server:start(Case, Opts),
    [{server, Case}, {port, beamai_grpc_server:port(Case)} | Config].

end_per_testcase(Case, _Config) ->
    _ = beamai_grpc_server:stop(Case),
    ok.

stop_twice(Config) ->
    ok = beamai_grpc_server:stop(?config(server, Config)),
    ?assertEqual({error, not_found}, beamai_grpc_server:stop(?config(server, Config))),
    ?assertEqual({error, not_found}, beamai_grpc_server:stop(no_such_server)).

opts(max_recv_early) -> #{max_recv_message_size => 1024};
opts(max_recv_compressed) -> #{max_recv_message_size => 1024};
opts(max_send) -> #{max_send_message_size => 100};
opts(max_recv_per_method) -> #{max_recv_message_size => #{<<"/bgstest.Echo/Unary">> => 100,
                                                           <<"bgstest.Echo">> => 100000}};
opts(header_size) -> #{max_header_size => 1024};
opts(compression_response) -> #{compression => [<<"deflate">>, <<"gzip">>]};
opts(interceptors) ->
    Owner = self(),
    I = fun(Tag) -> fun(Req, Ctx, #{method := M}, Next) ->
                            Owner ! {intercept, Tag, M},
                            case Next(Req#{text => <<(maps:get(text, Req, <<>>))/binary, Tag/binary>>}, Ctx) of
                                {ok, R, C} -> {ok, R#{text => <<(maps:get(text, R))/binary, ">", Tag/binary>>}, C};
                                Other -> Other
                            end
                    end end,
    #{unary_interceptors => [I(<<"A">>), I(<<"B">>)]};
opts(stream_interceptor_hooks) ->
    Hook = fun(S, Ctx, _Info, Next) ->
                   Next(bgs_stream_ref:add_hooks(S, #{on_send => fun(M) -> M#{text => <<"hooked">>} end,
                                                      on_recv => fun(M) -> M#{n => maps:get(n, M, 0) * 10} end}),
                        Ctx)
           end,
    #{stream_interceptors => [Hook]};
opts(auth) ->
    #{auth => fun(_Peer, Hs) ->
                      case maps:get(<<"authorization">>, Hs, undefined) of
                          <<"Bearer good">> -> ok;
                          _ -> {error, bg_error:new(unauthenticated, "bad token")}
                      end
              end};
opts(graceful_stop) -> #{shutdown_timeout => 5000};
%% 缓冲调小，让 cowboy 的 stream_buffer_full 告警在测试数据量下就能触发
opts(send_backpressure) -> #{http2_opts => #{max_stream_buffer_size => 1000000, max_connection_buffer_size => 2000000}};
opts(idle_timeout) -> #{keepalive => #{max_connection_idle => 300}};
opts(max_connection_age) -> #{max_connection_age => 1000, max_connection_age_grace => infinity};
opts(max_connection_age_grace) -> #{max_connection_age => 1000, max_connection_age_grace => 300};
opts(max_connection_age_stream) -> #{max_connection_age => 1000, max_connection_age_grace => infinity};
opts(tls_alpn) ->
    K = [{digest, sha256}, {key, {namedCurve, secp256r1}}],
    #{server_config := S} = public_key:pkix_test_data(#{server_chain => #{root => K, intermediates => [], peer => K},
                                                         client_chain => #{root => K, intermediates => [], peer => K}}),
    #{transport => tls, tls_opts => S};
opts(_) -> #{}.

%%--------------------------------------------------------------------
%% 裸 gun 客户端

conn(Config) -> conn(Config, #{}).
conn(Config, Opts) ->
    {ok, C} = gun:open("localhost", ?config(port, Config), maps:merge(#{protocols => [http2], retry => 0}, Opts)),
    {ok, http2} = gun:await_up(C, 5000),
    C.

base_headers() ->
    [{<<"content-type">>, <<"application/grpc">>}, {<<"te">>, <<"trailers">>}].

path(M) -> <<"/bgstest.Echo/", M/binary>>.

%% Extra 里的键覆盖缺省的
headers(Extra) ->
    [KV || {K, _} = KV <- base_headers(), not lists:keymember(K, 1, Extra)] ++ Extra.

frame(Msg) -> frame(Msg, #{}).
frame(Msg, Opts) ->
    {ok, F} = bg_frame:encode(bgstest_pb:encode_msg(Msg, ?T), Opts),
    iolist_to_binary(F).

%% 发一个完整请求（所有消息 + END_STREAM），收完整响应
call(Config, Method, Msgs) -> call(Config, Method, Msgs, []).
call(Config, Method, Msgs, Extra) ->
    C = conn(Config),
    try
        S = gun:headers(C, <<"POST">>, path(Method), headers(Extra)),
        gun:data(C, S, fin, [frame(M) || M <- Msgs]),
        collect(C, S)
    after
        gun:close(C)
    end.

%% → #{status, headers, data => [二进制消息], trailers, trailers_only}
collect(C, S) -> collect(C, S, #{data => <<>>}).
collect(C, S, Acc) ->
    case gun:await(C, S, 10000) of
        {response, fin, Status, Hs} -> Acc#{status => Status, headers => Hs, trailers_only => true, msgs => []};
        {response, nofin, Status, Hs} -> collect(C, S, Acc#{status => Status, headers => Hs, trailers_only => false});
        {data, nofin, D} -> collect(C, S, Acc#{data := <<(maps:get(data, Acc))/binary, D/binary>>});
        {data, fin, D} -> done(Acc#{data := <<(maps:get(data, Acc))/binary, D/binary>>, trailers => []});
        {trailers, T} -> done(Acc#{trailers => T})
    end.

done(#{data := D} = Acc) ->
    {ok, Msgs, _} = bg_frame:push(D, bg_frame:new(#{max_recv => infinity,
                                                   encoding => enc(maps:get(headers, Acc))})),
    Acc#{msgs => Msgs}.

enc(Hs) -> proplists:get_value(<<"grpc-encoding">>, Hs, <<"identity">>).

%% grpc 状态：Trailers-Only 时在响应头里，否则在 trailers 里
grpc_status(#{trailers_only := true, headers := Hs}) -> status_of(Hs);
grpc_status(#{trailers := T}) -> status_of(T).

status_of(Hs) ->
    {ok, S} = bg_status:from_header(proplists:get_value(<<"grpc-status">>, Hs)),
    S.

grpc_message(#{trailers_only := true, headers := Hs}) -> bg_message:decode(proplists:get_value(<<"grpc-message">>, Hs, <<>>));
grpc_message(#{trailers := T}) -> bg_message:decode(proplists:get_value(<<"grpc-message">>, T, <<>>)).

msgs(#{msgs := Ms}) -> [bgstest_pb:decode_msg(M, ?T) || M <- Ms].

%%--------------------------------------------------------------------
%% protocol

%% 正常 unary：200 + content-type + accept-encoding；一条消息；trailers 里 grpc-status 0
unary_wire(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"hi">>, n => 7}]),
    #{status := 200, headers := Hs, trailers_only := false, trailers := T} = R,
    ?assertEqual(<<"application/grpc">>, proplists:get_value(<<"content-type">>, Hs)),
    ?assertEqual(bg_compress:accept_header(), proplists:get_value(<<"grpc-accept-encoding">>, Hs)),
    ?assertEqual(<<"0">>, proplists:get_value(<<"grpc-status">>, T)),
    ?assertMatch([#{text := <<"hi">>, n := 7}], msgs(R)).

%% 立即失败用 Trailers-Only：一个带 END_STREAM 的 HEADERS，含 content-type 和 grpc-status
trailers_only_unknown_path(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, <<"/no.Such/Method">>, base_headers()),
    gun:data(C, S, fin, frame(#{})),
    R = collect(C, S),
    gun:close(C),
    ?assertMatch(#{status := 200, trailers_only := true}, R),
    ?assertEqual(unimplemented, grpc_status(R)),
    ?assertEqual(<<"application/grpc">>, proplists:get_value(<<"content-type">>, maps:get(headers, R))).

not_post(Config) ->
    C = conn(Config),
    S = gun:get(C, path(<<"Unary">>), base_headers()),
    {response, fin, 405, Hs} = gun:await(C, S, 5000),
    gun:close(C),
    ?assertEqual(<<"POST">>, proplists:get_value(<<"allow">>, Hs)).

not_grpc_content_type(Config) ->
    C = conn(Config),
    S = gun:post(C, path(<<"Unary">>), [{<<"content-type">>, <<"application/json">>}, {<<"te">>, <<"trailers">>}], <<"{}">>),
    ?assertMatch({response, fin, 415, _}, gun:await(C, S, 5000)),
    gun:close(C).

missing_te(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), [{<<"content-type">>, <<"application/grpc">>}]),
    gun:data(C, S, fin, frame(#{})),
    R = collect(C, S),
    gun:close(C),
    ?assertMatch(#{status := 400, trailers_only := true}, R),
    ?assertEqual(internal, grpc_status(R)).

%% application/grpc+proto 也接受，响应用同一个 subtype
any_subtype(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"p">>}], [{<<"content-type">>, <<"application/grpc+proto">>}]),
    ?assertEqual(ok, grpc_status(R)),
    ?assertEqual(<<"application/grpc">>, proplists:get_value(<<"content-type">>, maps:get(headers, R))).

unknown_subtype(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), [{<<"content-type">>, <<"application/grpc+thrift">>}, {<<"te">>, <<"trailers">>}]),
    gun:data(C, S, fin, <<>>),
    R = collect(C, S),
    gun:close(C),
    ?assertEqual(unimplemented, grpc_status(R)).

json_subtype(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), [{<<"content-type">>, <<"application/grpc+json">>}, {<<"te">>, <<"trailers">>}]),
    {ok, F} = bg_frame:encode(<<"{\"text\":\"j\",\"n\":3}">>),
    gun:data(C, S, fin, F),
    R = collect(C, S),
    gun:close(C),
    ?assertEqual(ok, grpc_status(R)),
    ?assertEqual(<<"application/grpc+json">>, proplists:get_value(<<"content-type">>, maps:get(headers, R))),
    [J] = maps:get(msgs, R),
    ?assertEqual(#{<<"text">> => <<"j">>, <<"n">> => 3}, json:decode(J)).

unimplemented_method(Config) ->
    R = call(Config, <<"Unimpl">>, [#{}]),
    ?assertEqual(unimplemented, grpc_status(R)),
    ?assertMatch(#{trailers_only := true}, R).

%% 服务端响应不带 user-agent（grpc-common.md §9.4）
no_user_agent_in_response(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"md">>}], [{<<"user-agent">>, <<"grpc-test/1.0">>}]),
    Hs = maps:get(headers, R) ++ maps:get(trailers, R),
    ?assertNot(lists:keymember(<<"user-agent">>, 1, Hs)).

%%--------------------------------------------------------------------
%% calls

server_stream(Config) ->
    R = call(Config, <<"ServerStream">>, [#{n => 5}]),
    ?assertEqual(ok, grpc_status(R)),
    ?assertEqual([1, 2, 3, 4, 5], [N || #{n := N} <- msgs(R)]),
    ?assertEqual(<<"5">>, proplists:get_value(<<"x-count">>, maps:get(trailers, R))).

%% 一条消息都没有：Trailers-Only，grpc-status 0（带上 set_trailers 的 metadata）
server_stream_empty(Config) ->
    R = call(Config, <<"ServerStream">>, [#{n => 0}]),
    ?assertMatch(#{trailers_only := true}, R),
    ?assertEqual(ok, grpc_status(R)),
    ?assertEqual(<<"0">>, proplists:get_value(<<"x-count">>, maps:get(headers, R))).

client_stream(Config) ->
    R = call(Config, <<"ClientStream">>, [#{text => <<"a">>, n => 1}, #{text => <<"b">>, n => 2}, #{text => <<"c">>, n => 3}]),
    ?assertEqual(ok, grpc_status(R)),
    ?assertMatch([#{text := <<"abc">>, n := 6}], msgs(R)).

%% 交替：发一条收一条，响应头先到（send_headers）
bidi(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Bidi">>), base_headers()),
    {response, nofin, 200, Hs} = gun:await(C, S, 5000),
    ?assertEqual(<<"1">>, proplists:get_value(<<"x-bidi">>, Hs)),
    Echo = fun(I) ->
                   gun:data(C, S, nofin, frame(#{n => I})),
                   {data, nofin, D} = gun:await(C, S, 5000),
                   {ok, [M], _} = bg_frame:push(D, bg_frame:new()),
                   maps:get(n, bgstest_pb:decode_msg(M, ?T))
           end,
    ?assertEqual([1, 2, 3], [Echo(I) || I <- [1, 2, 3]]),
    gun:data(C, S, fin, <<>>),
    {trailers, T} = gun:await(C, S, 5000),
    gun:close(C),
    ?assertEqual(<<"0">>, proplists:get_value(<<"grpc-status">>, T)).

%% 客户端还在发的时候服务端结束：trailers 之后 RST_STREAM NO_ERROR，客户端照样拿到状态
bidi_error(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Bidi">>), base_headers()),
    {response, nofin, 200, _} = gun:await(C, S, 5000),
    gun:data(C, S, nofin, frame(#{text => <<"stop">>})),
    {trailers, T} = gun:await(C, S, 5000),
    gun:close(C),
    ?assertEqual(<<"1">>, proplists:get_value(<<"grpc-status">>, T)).

unary_request_count(Config) ->
    ?assertEqual(internal, grpc_status(call(Config, <<"Unary">>, []))),
    ?assertEqual(internal, grpc_status(call(Config, <<"Unary">>, [#{n => 1}, #{n => 2}]))).

%% 请求 metadata（含 -bin、重复键）进 ctx；放进响应头和 trailers 往回带
metadata(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"md">>}],
             [{<<"x-a">>, <<"1">>}, {<<"x-bin">>, base64:encode(<<0, 1, 255>>, #{padding => false})}]),
    ?assertEqual(ok, grpc_status(R)),
    #{headers := Hs, trailers := T} = R,
    [?assertEqual([{<<"x-a">>, <<"1">>}, {<<"x-bin">>, <<0, 1, 255>>}],
                  lists:sort([KV || {K, _} = KV <- bg_metadata:from_headers(L), binary:match(K, <<"x-">>) =/= nomatch]))
     || L <- [Hs, T]].

%%--------------------------------------------------------------------
%% errors

error_with_details(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"error">>}]),
    {error, E} = bg_error:from_trailers(maps:get(headers, R), 200),
    ?assertMatch(#{status := invalid_argument, message := <<"bad text">>, details := [_]}, E),
    [{ok, 'google.rpc.BadRequest', _}] = [bg_error:unpack(D) || D <- maps:get(details, E)].

throw_error(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"throw">>}]),
    ?assertEqual(permission_denied, grpc_status(R)),
    ?assertEqual(<<"nope">>, grpc_message(R)).

%% 崩溃回 unknown，消息里没有崩溃原因
crash_does_not_leak(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"crash">>}]),
    ?assertEqual(unknown, grpc_status(R)),
    ?assertEqual(nomatch, binary:match(grpc_message(R), <<"secret">>)).

bad_return(Config) ->
    ?assertEqual(unknown, grpc_status(call(Config, <<"Unary">>, [#{text => <<"badreturn">>}]))).

%% 已经发过消息再出错：错误在 trailers 里
error_after_messages(Config) ->
    R = call(Config, <<"ServerStream">>, [#{text => <<"error_after">>}]),
    ?assertMatch(#{trailers_only := false}, R),
    ?assertEqual(1, length(msgs(R))),
    ?assertEqual(aborted, grpc_status(R)).

%%--------------------------------------------------------------------
%% limits

%% 帧头声明的长度超过上限：立刻回 resource_exhausted，不等消息体（§9.7）
max_recv_early(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), base_headers()),
    gun:data(C, S, nofin, <<0, 10000000:32>>),
    R = collect(C, S),
    gun:close(C),
    ?assertEqual(resource_exhausted, grpc_status(R)).

%% 压缩后很小、解压后超限
max_recv_compressed(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), base_headers() ++ [{<<"grpc-encoding">>, <<"gzip">>}]),
    gun:data(C, S, fin, frame(#{blob => binary:copy(<<0>>, 100000)}, #{compress => <<"gzip">>})),
    R2 = collect(C, S),
    gun:close(C),
    ?assertEqual(resource_exhausted, grpc_status(R2)).

%% 消息大小上限按方法 / 服务覆盖
max_recv_per_method(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), base_headers()),
    gun:data(C, S, fin, frame(#{blob => binary:copy(<<0>>, 1000)})),
    R = collect(C, S),
    %% Unary 的上限是 100 字节
    ?assertEqual(resource_exhausted, grpc_status(R)),
    gun:close(C),
    %% ServerStream 走服务名的上限（100000），1 KiB 的消息没问题
    C2 = conn(Config),
    S2 = gun:headers(C2, <<"POST">>, path(<<"ServerStream">>), base_headers()),
    gun:data(C2, S2, fin, frame(#{blob => binary:copy(<<0>>, 1000)})),
    R2 = collect(C2, S2),
    gun:close(C2),
    ?assertEqual(ok, grpc_status(R2)).

max_send(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"big">>, n => 1000}]),
    ?assertEqual(resource_exhausted, grpc_status(R)),
    ?assertEqual(ok, grpc_status(call(Config, <<"Unary">>, [#{text => <<"big">>, n => 10}]))).

header_size(Config) ->
    R = call(Config, <<"Unary">>, [#{}], [{<<"x-big">>, binary:copy(<<"a">>, 2000)}]),
    ?assertEqual(resource_exhausted, grpc_status(R)).

%%--------------------------------------------------------------------
%% flow

%% handler 不取消息时，对端被 HTTP/2 流控顶住：handler 邮箱里的消息有上限；之后照常收完
recv_backpressure(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"ClientStream">>), base_headers()),
    Blob = binary:copy(<<"z">>, 64 * 1024),
    N = 160,
    gun:data(C, S, nofin, frame(#{text => <<"noread:1000">>})),
    receive {handler, _} -> ok after 5000 -> ct:fail(no_handler) end,
    [gun:data(C, S, nofin, frame(#{n => 1, blob => Blob})) || _ <- lists:seq(1, N)],
    gun:data(C, S, fin, <<>>),
    Q = receive {queue_len, Q0} -> Q0 after 5000 -> ct:fail(no_queue_len) end,
    ct:pal("handler mailbox after 1 s without recv: ~b of ~b messages", [Q, N]),
    %% 窗口 ≈ 初始 1 MiB + 已转发未取 1 MiB 上限 + 对端初始窗口 64 KiB：约 33 条
    ?assert(Q < 60),
    R = collect(C, S),
    gun:close(C),
    ?assertMatch([#{n := 161}], msgs(R)).

%% 客户端不读（gun 手动流控）时，handler 的 send 被顶住；放开后全部送达
send_backpressure(Config) ->
    C = conn(Config, #{http2_opts => #{initial_stream_window_size => 65535, initial_connection_window_size => 65535}}),
    S = gun:headers(C, <<"POST">>, path(<<"ServerStream">>), base_headers(), #{flow => 1}),
    N = 200,
    gun:data(C, S, fin, frame(#{text => <<"report">>, n => N, blob => binary:copy(<<"y">>, 64 * 1024)})),
    receive {handler, _} -> ok after 5000 -> ct:fail(no_handler) end,
    timer:sleep(1000),
    Sent = drain_sent(0),
    ct:pal("messages handed to cowboy while the client does not read: ~b of ~b", [Sent, N]),
    ?assert(Sent < N),
    %% 放开：一直补流控直到收完
    R = collect_flow(C, S, <<>>),
    gun:close(C),
    ?assertEqual(N, length(R)).

drain_sent(Max) ->
    receive {sent, I} -> drain_sent(max(I, Max)) after 0 -> Max end.

collect_flow(C, S, Acc) ->
    gun:update_flow(C, S, 1000000),
    case gun:await(C, S, 10000) of
        {response, nofin, 200, _} -> collect_flow(C, S, Acc);
        {data, _, D} -> collect_flow(C, S, <<Acc/binary, D/binary>>);
        {trailers, T} ->
            <<"0">> = proplists:get_value(<<"grpc-status">>, T),
            {ok, Ms, _} = bg_frame:push(Acc, bg_frame:new(#{max_recv => infinity})),
            Ms
    end.

%%--------------------------------------------------------------------
%% features

%% deadline 到期：handler 被结束，回 deadline_exceeded
deadline(Config) ->
    T0 = erlang:monotonic_time(millisecond),
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), base_headers() ++ [{<<"grpc-timeout">>, <<"200m">>}]),
    gun:data(C, S, fin, frame(#{text => <<"report">>, n => 5000})),
    Pid = receive {handler, P} -> P after 5000 -> ct:fail(no_handler) end,
    Ref = monitor(process, Pid),
    R = collect(C, S),
    gun:close(C),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ?assertEqual(deadline_exceeded, grpc_status(R)),
    ?assert(Elapsed < 2000),
    receive {'DOWN', Ref, process, Pid, _} -> ok after 2000 -> ct:fail(handler_alive) end.

deadline_already_expired(Config) ->
    ?assertEqual(deadline_exceeded, grpc_status(call(Config, <<"Unary">>, [#{}], [{<<"grpc-timeout">>, <<"0n">>}]))).

bad_timeout(Config) ->
    ?assertEqual(internal, grpc_status(call(Config, <<"Unary">>, [#{}], [{<<"grpc-timeout">>, <<"123456789S">>}]))).

%% 客户端 RST_STREAM（gun:cancel）：handler 被结束
cancel(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"ServerStream">>), base_headers()),
    gun:data(C, S, fin, frame(#{text => <<"sleep">>, n => 10000})),
    Pid = receive {handler, P} -> P after 5000 -> ct:fail(no_handler) end,
    Ref = monitor(process, Pid),
    {response, nofin, 200, _} = gun:await(C, S, 5000),
    ok = gun:cancel(C, S),
    receive {'DOWN', Ref, process, Pid, Why} -> ct:pal("handler exit: ~p", [Why]) after 3000 -> ct:fail(handler_alive) end,
    gun:close(C).

compression_request(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), base_headers() ++ [{<<"grpc-encoding">>, <<"gzip">>}]),
    gun:data(C, S, fin, frame(#{text => <<"zip">>}, #{compress => <<"gzip">>})),
    R = collect(C, S),
    gun:close(C),
    ?assertEqual(ok, grpc_status(R)),
    ?assertMatch([#{text := <<"zip">>}], msgs(R)).

%% 服务端偏好 deflate、gzip；客户端只接受 gzip → 用 gzip；客户端没给 accept → 不压缩
compression_response(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"x">>}], [{<<"grpc-accept-encoding">>, <<"gzip,identity">>}]),
    ?assertEqual(<<"gzip">>, enc(maps:get(headers, R))),
    <<1, _/binary>> = maps:get(data, R),
    ?assertMatch([#{text := <<"x">>}], msgs(R)),
    R2 = call(Config, <<"Unary">>, [#{text => <<"x">>}]),
    ?assertEqual(<<"identity">>, enc(maps:get(headers, R2))),
    <<0, _/binary>> = maps:get(data, R2).

%% 不认识的 grpc-encoding：unimplemented，带 grpc-accept-encoding
compression_unknown(Config) ->
    R = call(Config, <<"Unary">>, [#{}], [{<<"grpc-encoding">>, <<"snappy">>}]),
    ?assertEqual(unimplemented, grpc_status(R)),
    ?assertEqual(bg_compress:accept_header(), proplists:get_value(<<"grpc-accept-encoding">>, maps:get(headers, R))).

%% 第一个拦截器在最外层
interceptors(Config) ->
    R = call(Config, <<"Unary">>, [#{text => <<"t:">>}]),
    ?assertMatch([#{text := <<"t:AB>B>A">>}], msgs(R)),
    receive {intercept, <<"A">>, <<"Unary">>} -> ok after 1000 -> ct:fail(no_a) end,
    receive {intercept, <<"B">>, <<"Unary">>} -> ok after 1000 -> ct:fail(no_b) end.

%% 流拦截器挂的钩子每条消息都经过
stream_interceptor_hooks(Config) ->
    R = call(Config, <<"ServerStream">>, [#{n => 2}]),
    ?assertEqual([<<"hooked">>, <<"hooked">>], [T || #{text := T} <- msgs(R)]),
    R2 = call(Config, <<"ClientStream">>, [#{text => <<"a">>, n => 1}, #{text => <<"b">>, n => 2}]),
    ?assertMatch([#{n := 30, text := <<"hooked">>}], msgs(R2)).

auth(Config) ->
    ?assertEqual(unauthenticated, grpc_status(call(Config, <<"Unary">>, [#{}]))),
    ?assertEqual(ok, grpc_status(call(Config, <<"Unary">>, [#{}], [{<<"authorization">>, <<"Bearer good">>}]))).

telemetry(Config) ->
    Self = self(),
    Id = {?MODULE, telemetry},
    ok = telemetry:attach_many(Id, [[beamai_grpc, server, rpc, start], [beamai_grpc, server, rpc, stop],
                                    [beamai_grpc, server, rpc, exception]],
                               fun(E, M, Meta, _) -> Self ! {ev, E, M, Meta} end, nil),
    try
        _ = call(Config, <<"Unary">>, [#{}]),
        receive {ev, [beamai_grpc, server, rpc, start], _, #{service := <<"bgstest.Echo">>, method := <<"Unary">>}} -> ok
        after 2000 -> ct:fail(no_start) end,
        receive {ev, [beamai_grpc, server, rpc, stop], #{duration := _}, #{status := ok}} -> ok
        after 2000 -> ct:fail(no_stop) end,
        _ = call(Config, <<"Unary">>, [#{text => <<"crash">>}]),
        receive {ev, [beamai_grpc, server, rpc, exception], _, #{kind := error, reason := secret_internal_reason}} -> ok
        after 2000 -> ct:fail(no_exception) end,
        receive {ev, [beamai_grpc, server, rpc, stop], _, #{status := unknown}} -> ok
        after 2000 -> ct:fail(no_stop_unknown) end
    after
        telemetry:detach(Id)
    end.

%%--------------------------------------------------------------------
%% lifecycle

%% stop：进行中的 RPC 做完；之后连不上
graceful_stop(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), base_headers()),
    gun:data(C, S, fin, frame(#{text => <<"report">>, n => 500})),
    receive {handler, _} -> ok after 5000 -> ct:fail(no_handler) end,
    Self = self(),
    spawn_link(fun() -> Self ! {stopped, beamai_grpc_server:stop(?config(server, Config))} end),
    R = collect(C, S),
    ?assertEqual(ok, grpc_status(R)),
    receive {stopped, ok} -> ok after 6000 -> ct:fail(not_stopped) end,
    gun:close(C),
    {ok, C2} = gun:open("localhost", ?config(port, Config), #{protocols => [http2], retry => 0}),
    ?assertMatch({error, _}, gun:await_up(C2, 1000)),
    gun:close(C2).

%% max_connection_idle → cowboy idle_timeout
idle_timeout(Config) ->
    C = conn(Config),
    receive {gun_down, C, http2, _, _} -> ok after 3000 -> ct:fail(still_up) end,
    gun:close(C).

tls_alpn(Config) ->
    {ok, C} = gun:open("localhost", ?config(port, Config),
                       #{transport => tls, tls_opts => [{verify, verify_none}], protocols => [http2], retry => 0}),
    {ok, http2} = gun:await_up(C, 5000),
    S = gun:headers(C, <<"POST">>, path(<<"Unary">>), base_headers()),
    gun:data(C, S, fin, frame(#{text => <<"tls">>})),
    R = collect(C, S),
    gun:close(C),
    ?assertMatch([#{text := <<"tls">>}], msgs(R)).

%% child_spec 嵌进别的监督树
child_spec(Config) ->
    Spec = beamai_grpc_server:child_spec(embedded,
                                         #{port => 0, services => #{<<"bgstest.Echo">> => #{module => bgs_test_impl,
                                                                                            pb => bgstest_pb}}}),
    {ok, Sup} = supervisor:start_link(bgs_test_sup, [Spec]),
    unlink(Sup),
    Port = beamai_grpc_server:port(embedded),
    R = call([{port, Port} | Config], <<"Unary">>, [#{text => <<"e">>}]),
    ?assertMatch([#{text := <<"e">>}], msgs(R)),
    exit(Sup, shutdown).

%%--------------------------------------------------------------------
%% MAX_CONNECTION_AGE（designs/grpc-server.md §12）

%% 到期后连接收到 GOAWAY（优雅关闭），随后连接结束；监听照常服务新连接
max_connection_age(Config) ->
    {ok, Sock} = gen_tcp:connect("localhost", ?config(port, Config),
                                 [binary, {active, false}, {packet, raw}]),
    ok = gen_tcp:send(Sock, h2_preface()),
    ?assertEqual(goaway, await_goaway(Sock, 10000)),
    %% 没有流的连接发完 GOAWAY 就结束
    ?assertEqual({error, closed}, await_closed(Sock, 5000)),
    gen_tcp:close(Sock),
    %% 监听还在
    R = call(Config, <<"Unary">>, [#{text => <<"after">>}]),
    ?assertEqual(ok, grpc_status(R)).

%% 宽限期到了连接还没结束就杀掉（这里的流一直挂着）
max_connection_age_grace(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"ServerStream">>), base_headers()),
    gun:data(C, S, fin, frame(#{text => <<"sleep">>, n => 20000})),
    Pid = receive {handler, P} -> P after 5000 -> ct:fail(no_handler) end,
    %% 服务端把连接杀掉，handler 进程跟着死（它和连接进程 link）
    ?assertEqual(true, await_dead(Pid, 8000)),
    gun:close(C).

%% 优雅关闭：GOAWAY 之后已经开着的流照常跑完
max_connection_age_stream(Config) ->
    C = conn(Config),
    S = gun:headers(C, <<"POST">>, path(<<"ServerStream">>), base_headers()),
    gun:data(C, S, fin, frame(#{text => <<"sleep">>, n => 3000})),
    R = collect(C, S),
    ?assertEqual(ok, grpc_status(R)),
    gun:close(C).

%% 选项写错在启动时就报，不等到运行时
bad_options(_Config) ->
    Base = #{port => 0, services => #{<<"bgstest.Echo">> => #{module => bgs_test_impl, pb => bgstest_pb}}},
    [?assertMatch({error, {bad_option, K, _}}, beamai_grpc_server:start(bad_opts, Base#{K => V}))
     || {K, V} <- [{max_connection_age, 0}, {max_connection_age, -5}, {max_connection_age_grace, soon},
                   {reflection, #{deps => some}}, {grpc_web, #{cors => "x"}}, {max_pending, 0}]],
    ?assertError({bad_option, max_connection_age, 0}, beamai_grpc_server:child_spec(bad_opts, Base#{max_connection_age => 0})).

%% 连接年龄的宽限期 = cowboy 的 goaway_complete_timeout（以前固定是 shutdown_timeout，infinity 实际只有约 31 s）
max_connection_age_goaway_timeout(_Config) ->
    Base = #{port => 0, services => #{<<"bgstest.Echo">> => #{module => bgs_test_impl, pb => bgstest_pb}}, max_connection_age => 60000},
    T = fun(Opts) ->
                {ok, _} = beamai_grpc_server:start(age_t, maps:merge(Base, Opts)),
                #{goaway_complete_timeout := V} = ranch:get_protocol_options({beamai_grpc_server, age_t}),
                ok = beamai_grpc_server:stop(age_t),
                V
        end,
    ?assertEqual(infinity, T(#{})),
    ?assertEqual(120000, T(#{max_connection_age_grace => 120000})),
    ?assertEqual(30000, T(#{max_connection_age_grace => 10})),
    ?assertEqual(30000, T(#{max_connection_age => infinity})).

%%--------------------------------------------------------------------
%% HTTP/2 裸连接（只看线上的帧）

h2_preface() ->
    <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", 0:24, 4:8, 0:8, 0:32>>.

%% 读到 GOAWAY 帧（类型 7）
await_goaway(Sock, Timeout) ->
    case gen_tcp:recv(Sock, 9, Timeout) of
        {ok, <<Len:24, 7:8, _/binary>>} ->
            {ok, _} = gen_tcp:recv(Sock, Len, Timeout),
            goaway;
        {ok, <<Len:24, _Type:8, _/binary>>} ->
            {ok, _} = gen_tcp:recv(Sock, Len, Timeout),
            await_goaway(Sock, Timeout);
        {error, Reason} ->
            {error, Reason}
    end.

%% 等对端关掉连接
await_closed(Sock, Timeout) ->
    case gen_tcp:recv(Sock, 1, Timeout) of
        {error, closed} -> {error, closed};
        {error, Reason} -> {error, Reason};
        {ok, _} -> await_closed(Sock, Timeout)
    end.

%% 等进程死掉；超时返回 false
await_dead(Pid, Timeout) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    await_dead_loop(Pid, Deadline).

await_dead_loop(Pid, Deadline) ->
    case is_process_alive(Pid) of
        false -> true;
        true ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> false;
                false -> timer:sleep(50), await_dead_loop(Pid, Deadline)
            end
    end.
