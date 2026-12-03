-module(bpc_cli_SUITE).
-moduledoc """
命令行 `beamai_protoc_cli`（M6-07）与 gRPC 桩（M6-05）：参数解析、退出码、输出位置、
descriptor 与 protoc 相同的选项；桩模块的 callback、导出、方法元数据、对 `bgc` 的调用形状。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() -> [cli_basic, cli_errors, cli_options, stubs_server, stubs_client, stubs_no_package].

-define(PROTO, <<"syntax = \"proto3\"; package route.v1;
message Point { int32 x = 1; }
message Summary { int32 n = 1; }
service RouteGuide {
  rpc GetFeature(Point) returns (Point);
  rpc ListFeatures(Point) returns (stream Point);
  rpc RecordRoute(stream Point) returns (Summary);
  rpc RouteChat(stream Point) returns (stream Point);
}
">>).

init_per_testcase(Case, Config) ->
    Dir = filename:join(?config(priv_dir, Config), atom_to_list(Case)),
    ok = filelib:ensure_path(filename:join(Dir, "proto")),
    ok = file:write_file(filename:join(Dir, "proto/route.proto"), ?PROTO),
    [{dir, Dir} | Config].

end_per_testcase(_Case, _Config) -> ok.

p(Config, Rel) -> filename:join(?config(dir, Config), Rel).

%% 跑一次，吞掉 stdout / stderr 的输出
run(Args) ->
    {ok, Dev} = file:open("/dev/null", [write]),
    Old = group_leader(),
    group_leader(Dev, self()),
    try beamai_protoc_cli:run(Args)
    after group_leader(Old, self()), file:close(Dev)
    end.

%%--------------------------------------------------------------------

cli_basic(Config) ->
    Out = p(Config, "out"),
    ?assertEqual(0, run(["-I", p(Config, "proto"), "--erl_out=" ++ Out, p(Config, "proto/route.proto")])),
    ?assert(filelib:is_regular(filename:join(Out, "route_pb.erl"))),
    ?assert(filelib:is_regular(filename:join(Out, "route_pb.hrl"))),
    ?assertNot(filelib:is_regular(filename:join(Out, "route_v1_route_guide_client.erl"))),
    ?assertEqual(0, run(["--version"])),
    ?assertEqual(0, run(["-h"])).

cli_errors(Config) ->
    ok = file:write_file(p(Config, "proto/bad.proto"), <<"syntax = \"proto3\"; message B { int32 a = 1; int32 a = 2; }">>),
    ?assertEqual(1, run(["-I" ++ p(Config, "proto"), p(Config, "proto/bad.proto")])),
    ?assertEqual(1, run([p(Config, "proto/missing.proto")])),
    ?assertEqual(2, run(["--bogus", p(Config, "proto/route.proto")])),
    ?assertEqual(2, run(["--grpc_out=nothing", p(Config, "proto/route.proto")])),
    ?assertEqual(2, run([])).

cli_options(Config) ->
    Out = p(Config, "o"),
    Hrl = p(Config, "h"),
    Set = p(Config, "set.binpb"),
    ?assertEqual(0, run(["--proto_path=" ++ p(Config, "proto"), "--erl_out=" ++ Out, "--hrl_out=" ++ Hrl,
                         "--module_name=by_package", "--module_name_suffix=_proto", "--grpc_out=client",
                         "--descriptor_set_out=" ++ Set, "--no_json", p(Config, "proto/route.proto")])),
    ?assert(filelib:is_regular(filename:join(Out, "route_v1_proto.erl"))),
    ?assert(filelib:is_regular(filename:join(Hrl, "route_v1_proto.hrl"))),
    ?assert(filelib:is_regular(filename:join(Out, "route_v1_route_guide_client.erl"))),
    ?assertNot(filelib:is_regular(filename:join(Out, "route_v1_route_guide_bhvr.erl"))),
    {ok, Bin} = file:read_file(Set),
    ?assertMatch(#{file := [#{name := <<"route.proto">>}]},
                 google_protobuf_descriptor_pb:decode_msg(Bin, 'google.protobuf.FileDescriptorSet')),
    {ok, Src} = file:read_file(filename:join(Out, "route_v1_proto.erl")),
    ?assertEqual(nomatch, binary:match(Src, <<"to_json">>)).

%% 生成 + 编译 + 加载，返回各模块
gen(Config, Proto, Opts) ->
    Out = p(Config, "gen"),
    ok = file:write_file(p(Config, "proto/x.proto"), Proto),
    {ok, [#{module := Pb, grpc := Stubs}]} =
        beamai_protoc:compile_file(p(Config, "proto/x.proto"), [{out_erl, Out} | Opts]),
    [begin
         {ok, M, B} = compile:file(F, [binary, return_errors]),
         {module, M} = code:load_binary(M, F, B),
         M
     end || F <- [filename:join(Out, atom_to_list(Pb) ++ ".erl") | Stubs]].

stubs_server(Config) ->
    [Pb, Bhvr] = gen(Config, ?PROTO, [{grpc, [server]}]),
    ?assertEqual(route_v1_route_guide_bhvr, Bhvr),
    ?assertEqual([{get_feature, 2}, {list_features, 2}, {record_route, 1}, {route_chat, 1}],
                 lists:sort(Bhvr:behaviour_info(callbacks))),
    ?assertEqual(Pb, Bhvr:pb_module()),
    ?assertMatch(#{name := <<"route.v1.RouteGuide">>, methods := [_, _, _, _]}, Bhvr:service()),
    %% 实现 behaviour 的模块能编译、没有缺 callback 的告警
    Impl = p(Config, "impl.erl"),
    ok = file:write_file(Impl, <<"-module(impl). -behaviour(route_v1_route_guide_bhvr).
-export([get_feature/2, list_features/2, record_route/1, route_chat/1]).
get_feature(R, C) -> {ok, R, C}. list_features(_, _) -> ok. record_route(S) -> {ok, #{}, S}. route_chat(_) -> ok.">>),
    {ok, impl, Bin, []} = compile:file(Impl, [binary, return, {i, p(Config, "gen")}, {pa, p(Config, "gen")}]),
    ?assert(is_binary(Bin)).

stubs_client(Config) ->
    [_Pb, Client] = gen(Config, ?PROTO, [{grpc, [{client, true}, {server, false}]}]),
    ?assertEqual(route_v1_route_guide_client, Client),
    Exports = lists:sort([FA || {F, _} = FA <- Client:module_info(exports), F =/= module_info]),
    ?assertEqual([{get_feature, 2}, {get_feature, 3}, {list_features, 2}, {list_features, 3},
                  {record_route, 1}, {record_route, 2}, {route_chat, 1}, {route_chat, 2}], Exports),
    %% 用 meck 换掉还不存在的 bgc，看调用形状
    ok = meck:new(bgc, [non_strict]),
    try
        Self = self(),
        meck:expect(bgc, unary, fun(Ch, Def, Req, Opts) -> {unary, Ch, Def, Req, Opts} end),
        meck:expect(bgc, stream, fun(Ch, Def, Opts) -> Self ! {stream, Ch, Def, Opts}, {ok, s} end),
        meck:expect(bgc, send, fun(s, M) -> Self ! {send, M}, ok end),
        meck:expect(bgc, close_send, fun(s) -> Self ! close_send, ok end),
        {unary, ch, Def, #{x := 1}, #{}} = Client:get_feature(ch, #{x => 1}),
        ?assertEqual(#{service => <<"route.v1.RouteGuide">>, name => <<"GetFeature">>,
                       path => <<"/route.v1.RouteGuide/GetFeature">>, input => 'route.v1.Point',
                       output => 'route.v1.Point', input_stream => false, output_stream => false,
                       idempotency => 'IDEMPOTENCY_UNKNOWN', pb_module => x_pb}, Def),
        {unary, ch, _, _, #{timeout := 5}} = Client:get_feature(ch, #{}, #{timeout => 5}),
        %% server streaming：开流、发请求、关发送方向
        ?assertEqual({ok, s}, Client:list_features(ch, #{x => 2})),
        receive {stream, ch, #{name := <<"ListFeatures">>, output_stream := true}, #{}} -> ok after 0 -> ct:fail(no_stream) end,
        receive {send, #{x := 2}} -> ok after 0 -> ct:fail(no_send) end,
        receive close_send -> ok after 0 -> ct:fail(no_close) end,
        %% client streaming / bidi：只开流
        ?assertEqual({ok, s}, Client:route_chat(ch)),
        receive {stream, ch, #{name := <<"RouteChat">>, input_stream := true}, #{}} -> ok after 0 -> ct:fail(no_stream) end
    after
        meck:unload(bgc)
    end.

stubs_no_package(Config) ->
    [_, Bhvr, Client] = gen(Config, <<"syntax = \"proto3\"; message M {} service HTTPProxy { rpc Get(M) returns (M); }">>,
                            [{grpc, true}]),
    ?assertEqual({http_proxy_bhvr, http_proxy_client}, {Bhvr, Client}).
