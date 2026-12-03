-module(bgs_builtin_SUITE).
-moduledoc """
内置服务（M11-01 / M11-02，grpc-server.md §9）：health v1 的 Check / List / Watch、`set_status`、
停机时 NOT_SERVING、`child_spec` 启动时的初始状态；reflection v1 与 v1alpha 的五类请求。
客户端用本仓的 `bgc`，方法元数据直接取生成的 `grpc_*_pb:service/1`。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

-define(PROTO, <<"syntax = \"proto3\"; package bgbt;
import \"google/protobuf/descriptor.proto\";
extend google.protobuf.MessageOptions { int32 bgbt_tag = 50001; }
message Msg { option (bgbt_tag) = 7; string text = 1; int32 n = 2; bytes blob = 3; }
service Echo { rpc Unary(Msg) returns (Msg); }
">>).
-define(SVC, <<"bgbt.Echo">>).
-define(HEALTH, <<"grpc.health.v1.Health">>).
-define(R1, <<"grpc.reflection.v1.ServerReflection">>).
-define(R1A, <<"grpc.reflection.v1alpha.ServerReflection">>).

all() ->
    [{group, health}, {group, reflection}, disabled_by_default].

groups() ->
    [{health, [], [check_initial, set_status, list, watch, watch_ends_on_stop, child_spec_initial]},
     {reflection, [], [list_services, file_containing_symbol, file_by_filename, extensions, not_found,
                       v1alpha, deps_none]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([beamai_grpc_client, beamai_grpc_server]),
    Dir = ?config(priv_dir, Config),
    File = filename:join(Dir, "bgbt.proto"),
    ok = file:write_file(File, ?PROTO),
    {ok, [#{erl := Erl}]} = beamai_protoc:compile_file(File, [{out_erl, Dir}, {include_paths, [Dir]}]),
    {ok, M, B} = compile:file(Erl, [binary, return_errors]),
    {module, M} = code:load_binary(M, Erl, B),
    ok = bpb_registry:register(M),
    Config.

end_per_suite(_Config) -> ok.

init_per_testcase(Case, Config) ->
    persistent_term:put({bgs_test, owner}, self()),
    Port = server(Case, #{health => true, reflection => true}),
    {ok, _} = beamai_grpc_client:start_channel(Case, {"localhost", Port}, #{}),
    [{ch, Case} | Config].

end_per_testcase(Case, _Config) ->
    _ = beamai_grpc_client:stop_channel(Case),
    _ = beamai_grpc_server:stop(Case),
    ok.

server(Name, Opts) ->
    {ok, _} = beamai_grpc_server:start(Name, maps:merge(#{port => 0, services => #{?SVC => #{module => bgs_test_impl,
                                                                                           pb => bgbt_pb}}},
                                                         Opts)),
    beamai_grpc_server:port(Name).

method(Pb, Svc, Name) ->
    #{methods := Ms} = Pb:service(Svc),
    [M] = [M#{service => Svc, pb_module => Pb} || #{name := N} = M <- Ms, N =:= Name],
    M.

%% 跳过响应头
recv(S) ->
    case bgc:recv(S, 2000) of
        {headers, _} -> recv(S);
        R -> R
    end.

health(Ch, Name, Req) -> bgc:unary(Ch, method(grpc_health_v1_health_pb, ?HEALTH, Name), Req, #{timeout => 5000}).

%%--------------------------------------------------------------------
%% health

check_initial(Config) ->
    Ch = ?config(ch, Config),
    ?assertMatch({ok, #{status := 'SERVING'}, _}, health(Ch, <<"Check">>, #{})),
    ?assertMatch({ok, #{status := 'SERVING'}, _}, health(Ch, <<"Check">>, #{service => ?SVC})),
    ?assertMatch({ok, #{status := 'SERVING'}, _}, health(Ch, <<"Check">>, #{service => ?HEALTH})),
    ?assertMatch({error, #{status := not_found}}, health(Ch, <<"Check">>, #{service => <<"no.Such">>})).

set_status(Config) ->
    Ch = ?config(ch, Config),
    ok = beamai_grpc_health:set_status(set_status, ?SVC, not_serving),
    ?assertMatch({ok, #{status := 'NOT_SERVING'}, _}, health(Ch, <<"Check">>, #{service => ?SVC})),
    ok = beamai_grpc_health:set_status(set_status, <<"extra.Svc">>, serving),
    ?assertMatch({ok, #{status := 'SERVING'}, _}, health(Ch, <<"Check">>, #{service => <<"extra.Svc">>})),
    ok = beamai_grpc_health:set_status(set_status, ?SVC, service_unknown),
    ?assertMatch({error, #{status := not_found}}, health(Ch, <<"Check">>, #{service => ?SVC})),
    %% 另一个 server 的状态互不影响
    ?assertEqual(service_unknown, beamai_grpc_health:status(other_server, <<"extra.Svc">>)).

list(Config) ->
    Ch = ?config(ch, Config),
    ok = beamai_grpc_health:set_status(list, ?SVC, not_serving),
    {ok, #{statuses := St}, _} = health(Ch, <<"List">>, #{}),
    ?assertEqual(#{<<>> => #{status => 'SERVING'}, ?SVC => #{status => 'NOT_SERVING'},
                   ?HEALTH => #{status => 'SERVING'}, ?R1 => #{status => 'SERVING'},
                   ?R1A => #{status => 'SERVING'}}, St).

watch(Config) ->
    Ch = ?config(ch, Config),
    {ok, S} = watch_stream(Ch, <<"later.Svc">>),
    ?assertMatch({ok, #{status := 'SERVICE_UNKNOWN'}}, recv(S)),
    ok = beamai_grpc_health:set_status(watch, <<"later.Svc">>, serving),
    ?assertMatch({ok, #{status := 'SERVING'}}, recv(S)),
    %% 相同的状态不重复发
    ok = beamai_grpc_health:set_status(watch, <<"later.Svc">>, serving),
    ok = beamai_grpc_health:set_status(watch, <<"later.Svc">>, not_serving),
    ?assertMatch({ok, #{status := 'NOT_SERVING'}}, recv(S)),
    ok = beamai_grpc_health:set_status(watch, <<"later.Svc">>, service_unknown),
    ?assertMatch({ok, #{status := 'SERVICE_UNKNOWN'}}, recv(S)),
    ok = bgc:cancel(S),
    %% 订阅随 handler 退出清掉
    timer:sleep(100),
    #{subs := Subs} = sys:get_state(beamai_grpc_health),
    ?assertEqual(#{}, Subs).

watch_stream(Ch, Svc) ->
    {ok, S} = bgc:stream(Ch, method(grpc_health_v1_health_pb, ?HEALTH, <<"Watch">>), #{}),
    ok = bgc:send(S, #{service => Svc}),
    ok = bgc:close_send(S),
    {ok, S}.

%% 停机：Watch 先收到 NOT_SERVING，再以 unavailable 结束；停机不被 Watch 拖住
watch_ends_on_stop(Config) ->
    Ch = ?config(ch, Config),
    {ok, S} = watch_stream(Ch, <<>>),
    ?assertMatch({ok, #{status := 'SERVING'}}, recv(S)),
    T0 = erlang:monotonic_time(millisecond),
    ok = beamai_grpc_server:stop(watch_ends_on_stop),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 2000),
    ?assertMatch({ok, #{status := 'NOT_SERVING'}}, recv(S)),
    ?assertMatch({error, #{status := unavailable}}, recv(S)),
    ?assertEqual(#{}, beamai_grpc_health:statuses(watch_ends_on_stop)).

%% child_spec：监听由宿主的监督树启动，初始状态照样设上
child_spec_initial(_Config) ->
    Spec = beamai_grpc_server:child_spec(cs_server, #{port => 0, health => true,
                                                        services => #{?SVC => #{module => bgs_test_impl,
                                                                                pb => bgbt_pb}}}),
    {ok, Sup} = supervisor:start_link(bgs_test_sup, [Spec]),
    try
        ?assertEqual(serving, beamai_grpc_health:status(cs_server, <<>>)),
        ?assertEqual(serving, beamai_grpc_health:status(cs_server, ?SVC))
    after
        unlink(Sup), exit(Sup, shutdown),
        beamai_grpc_health:clear(cs_server)
    end.

disabled_by_default(_Config) ->
    Port = server(plain_server, #{}),
    {ok, _} = beamai_grpc_client:start_channel(plain_ch, {"localhost", Port}, #{}),
    try
        ?assertMatch({error, #{status := unimplemented}}, health(plain_ch, <<"Check">>, #{})),
        ?assertEqual(#{}, beamai_grpc_health:statuses(plain_server))
    after
        beamai_grpc_client:stop_channel(plain_ch),
        beamai_grpc_server:stop(plain_server)
    end.

%%--------------------------------------------------------------------
%% reflection

refl(Ch) -> refl(Ch, grpc_reflection_v1_reflection_pb, ?R1).
refl(Ch, Pb, Svc) ->
    {ok, S} = bgc:stream(Ch, method(Pb, Svc, <<"ServerReflectionInfo">>), #{timeout => 5000}),
    S.

ask(S, Req) ->
    ok = bgc:send(S, #{host => <<"h">>, message_request => Req}),
    {ok, #{valid_host := <<"h">>, original_request := #{message_request := Req}, message_response := R}} =
        recv(S),
    R.

fd_names(Fds) ->
    [maps:get(name, google_protobuf_descriptor_pb:decode_msg(Fd, 'google.protobuf.FileDescriptorProto'))
     || Fd <- Fds].

list_services(Config) ->
    S = refl(?config(ch, Config)),
    ?assertEqual({list_services_response, #{service => [#{name => ?SVC}, #{name => ?HEALTH}, #{name => ?R1},
                                                         #{name => ?R1A}]}},
                 ask(S, {list_services, <<>>})),
    ok = bgc:close_send(S),
    ?assertMatch({ok, [], _}, bgc:recv_all(S, 2000)).

%% 第一次带上依赖（descriptor.proto）；同一个流上再问同一个文件里的符号，依赖不再发
file_containing_symbol(Config) ->
    S = refl(?config(ch, Config)),
    {file_descriptor_response, #{file_descriptor_proto := Fds}} = ask(S, {file_containing_symbol, ?SVC}),
    ?assertEqual([<<"bgbt.proto">>, <<"google/protobuf/descriptor.proto">>], fd_names(Fds)),
    {file_descriptor_response, #{file_descriptor_proto := Fds2}} =
        ask(S, {file_containing_symbol, <<"bgbt.Msg">>}),
    ?assertEqual([<<"bgbt.proto">>], fd_names(Fds2)),
    %% 方法名也算符号
    {file_descriptor_response, #{file_descriptor_proto := Fds3}} =
        ask(S, {file_containing_symbol, <<"bgbt.Echo.Unary">>}),
    ?assertEqual([<<"bgbt.proto">>], fd_names(Fds3)),
    %% 新的流重新计
    S2 = refl(?config(ch, Config)),
    {file_descriptor_response, #{file_descriptor_proto := Fds4}} = ask(S2, {file_containing_symbol, <<"bgbt.Msg">>}),
    ?assertEqual(2, length(Fds4)).

file_by_filename(Config) ->
    S = refl(?config(ch, Config)),
    {file_descriptor_response, #{file_descriptor_proto := Fds}} =
        ask(S, {file_by_filename, <<"grpc/health/v1/health.proto">>}),
    ?assertEqual([<<"grpc/health/v1/health.proto">>], fd_names(Fds)),
    #{package := <<"grpc.health.v1">>, service := [#{name := <<"Health">>}]} =
        google_protobuf_descriptor_pb:decode_msg(hd(Fds), 'google.protobuf.FileDescriptorProto').

extensions(Config) ->
    S = refl(?config(ch, Config)),
    {all_extension_numbers_response, #{base_type_name := <<"google.protobuf.MessageOptions">>,
                                       extension_number := Ns}} =
        ask(S, {all_extension_numbers_of_type, <<"google.protobuf.MessageOptions">>}),
    ?assert(lists:member(50001, Ns)),
    {file_descriptor_response, #{file_descriptor_proto := Fds}} =
        ask(S, {file_containing_extension, #{containing_type => <<"google.protobuf.MessageOptions">>,
                                              extension_number => 50001}}),
    ?assertEqual(<<"bgbt.proto">>, hd(fd_names(Fds))),
    {file_descriptor_response, _} = ask(S, {file_containing_symbol, <<"bgbt.bgbt_tag">>}).

not_found(Config) ->
    S = refl(?config(ch, Config)),
    ?assertMatch({error_response, #{error_code := 5}}, ask(S, {file_by_filename, <<"no/such.proto">>})),
    ?assertMatch({error_response, #{error_code := 5}}, ask(S, {file_containing_symbol, <<"no.Such">>})),
    ?assertMatch({error_response, #{error_code := 5}},
                 ask(S, {file_containing_extension, #{containing_type => <<"bgbt.Msg">>, extension_number => 9}})),
    ?assertMatch({error_response, #{error_code := 5}}, ask(S, {all_extension_numbers_of_type, <<"no.Such">>})),
    %% 出错之后流照常可用
    ?assertMatch({list_services_response, _}, ask(S, {list_services, <<>>})).

v1alpha(Config) ->
    S = refl(?config(ch, Config), grpc_reflection_v1alpha_reflection_pb, ?R1A),
    ?assertMatch({list_services_response, #{service := [_, _, _, _]}}, ask(S, {list_services, <<>>})),
    {file_descriptor_response, #{file_descriptor_proto := Fds}} = ask(S, {file_containing_symbol, ?R1A}),
    ?assertEqual([<<"grpc/reflection/v1alpha/reflection.proto">>], fd_names(Fds)).

%% 依赖可配：deps => none 时只回请求的文件
deps_none(_Config) ->
    Port = server(deps_none_server, #{reflection => #{deps => none}}),
    {ok, _} = beamai_grpc_client:start_channel(deps_none_ch, {"localhost", Port}, #{}),
    try
        S = refl(deps_none_ch),
        {file_descriptor_response, #{file_descriptor_proto := Fds}} =
            ask(S, {file_containing_symbol, ?SVC}),
        ?assertEqual([<<"bgbt.proto">>], fd_names(Fds)),
        {file_descriptor_response, #{file_descriptor_proto := Fds2}} =
            ask(S, {file_by_filename, <<"bgbt.proto">>}),
        ?assertEqual([<<"bgbt.proto">>], fd_names(Fds2))
    after
        beamai_grpc_client:stop_channel(deps_none_ch),
        beamai_grpc_server:stop(deps_none_server)
    end.
