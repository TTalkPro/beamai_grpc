-module(rbg_compile_SUITE).
-moduledoc """
插件核心 `rbg_compile`（M6-01～04）：生成位置、增量判断（含只被 import 的文件改动、选项
改动、.proto 增删）、clean 只删生成物、descriptor、依赖的 `priv/proto`、错误。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [generate, incremental, imported_change, options_change, removed_proto, clean_only_generated,
     descriptor, dep_proto_dirs, errors, no_protos].

init_per_testcase(Case, Config) ->
    Dir = filename:join(?config(priv_dir, Config), atom_to_list(Case)),
    ok = write(Dir, "proto/greet.proto", <<"syntax = \"proto3\"; package demo;
import \"shared/types.proto\";
message Req { shared.Name name = 1; }
message Resp { string text = 1; }
service Greeter { rpc SayHello(Req) returns (Resp); rpc Chat(stream Req) returns (stream Resp); }
">>),
    ok = write(Dir, "third_party/shared/types.proto", <<"syntax = \"proto3\"; package shared; message Name { string v = 1; }">>),
    [{dir, Dir} | Config].

end_per_testcase(_Case, _Config) -> ok.

write(Dir, Rel, Data) ->
    P = filename:join(Dir, Rel),
    ok = filelib:ensure_dir(P),
    file:write_file(P, Data).

ctx(Config) -> ctx(Config, []).
ctx(Config, Extra) ->
    Dir = ?config(dir, Config),
    #{app => demo, dir => Dir, base_dir => filename:join(Dir, "_build/default"),
      config => Extra ++ [{include_paths, ["proto", "third_party"]}],
      dep_proto_dirs => [], plugin_vsn => "1.0.0",
      log => fun(_, _, _) -> ok end}.

exists(Config, Rel) -> filelib:is_regular(filename:join(?config(dir, Config), Rel)).

%%--------------------------------------------------------------------

generate(Config) ->
    ?assertEqual({ok, compiled}, rbg_compile:compile(ctx(Config), false)),
    [?assert(exists(Config, F)) || F <- ["src/pb/greet_pb.erl", "include/greet_pb.hrl",
                                         "src/pb/demo_greeter_bhvr.erl", "src/pb/demo_greeter_client.erl"]],
    %% 只被 import 的文件不在 protos 目录里，不生成
    ?assertNot(exists(Config, "src/pb/types_pb.erl")),
    ?assert(filelib:is_regular(rbg_compile:manifest_path(ctx(Config)))),
    %% grpc 关掉一半
    ?assertEqual({ok, compiled}, rbg_compile:compile(ctx(Config, [{grpc, [{client, false}]}]), false)),
    ?assert(exists(Config, "src/pb/demo_greeter_bhvr.erl")),
    ?assertNot(exists(Config, "src/pb/demo_greeter_client.erl")).

incremental(Config) ->
    {ok, compiled} = rbg_compile:compile(ctx(Config), false),
    ?assertEqual({ok, up_to_date}, rbg_compile:compile(ctx(Config), false)),
    ?assertEqual({ok, compiled}, rbg_compile:compile(ctx(Config), true)),
    %% 输出被删 → 重编
    ok = file:delete(filename:join(?config(dir, Config), "src/pb/greet_pb.erl")),
    ?assertEqual({ok, compiled}, rbg_compile:compile(ctx(Config), false)),
    %% 插件版本变了 → 重编
    ?assertEqual({ok, compiled}, rbg_compile:compile((ctx(Config))#{plugin_vsn := "2.0.0"}, false)),
    %% 源文件内容变了（同一秒内也能发现：按内容哈希）
    ok = write(?config(dir, Config), "proto/greet.proto",
               <<"syntax = \"proto3\"; package demo; message Req { int32 n = 1; }">>),
    ?assertEqual({ok, compiled}, rbg_compile:compile((ctx(Config))#{plugin_vsn := "2.0.0"}, false)).

imported_change(Config) ->
    {ok, compiled} = rbg_compile:compile(ctx(Config), false),
    ok = write(?config(dir, Config), "third_party/shared/types.proto",
               <<"syntax = \"proto3\"; package shared; message Name { string v = 1; int32 n = 2; }">>),
    ?assertEqual({ok, compiled}, rbg_compile:compile(ctx(Config), false)),
    ?assertEqual({ok, up_to_date}, rbg_compile:compile(ctx(Config), false)).

options_change(Config) ->
    {ok, compiled} = rbg_compile:compile(ctx(Config), false),
    ?assertEqual({ok, compiled}, rbg_compile:compile(ctx(Config, [{module_name_suffix, "_gen"}]), false)),
    %% 旧名字的输出被删掉
    ?assert(exists(Config, "src/pb/greet_gen.erl")),
    ?assertNot(exists(Config, "src/pb/greet_pb.erl")).

removed_proto(Config) ->
    ok = write(?config(dir, Config), "proto/extra.proto", <<"syntax = \"proto3\"; package demo; message X {}">>),
    {ok, compiled} = rbg_compile:compile(ctx(Config), false),
    ?assert(exists(Config, "src/pb/extra_pb.erl")),
    ok = file:delete(filename:join(?config(dir, Config), "proto/extra.proto")),
    ?assertEqual({ok, compiled}, rbg_compile:compile(ctx(Config), false)),
    ?assertNot(exists(Config, "src/pb/extra_pb.erl")),
    ?assertNot(exists(Config, "include/extra_pb.hrl")).

clean_only_generated(Config) ->
    {ok, compiled} = rbg_compile:compile(ctx(Config), false),
    ok = write(?config(dir, Config), "src/pb/handwritten.erl", <<"-module(handwritten).\n">>),
    ok = write(?config(dir, Config), "include/mine.hrl", <<"%% mine\n">>),
    ?assertEqual({ok, 4}, rbg_compile:clean(ctx(Config))),
    ?assert(exists(Config, "src/pb/handwritten.erl")),
    ?assert(exists(Config, "include/mine.hrl")),
    ?assert(exists(Config, "proto/greet.proto")),
    ?assertNot(exists(Config, "src/pb/greet_pb.erl")),
    ?assertNot(filelib:is_regular(rbg_compile:manifest_path(ctx(Config)))),
    ?assertEqual({ok, 0}, rbg_compile:clean(ctx(Config))).

descriptor(Config) ->
    Out = filename:join(?config(dir, Config), "set.binpb"),
    ?assertEqual(ok, rbg_compile:descriptor(ctx(Config), Out)),
    {ok, Bin} = file:read_file(Out),
    #{file := Files} = google_protobuf_descriptor_pb:decode_msg(Bin, 'google.protobuf.FileDescriptorSet'),
    ?assertEqual([<<"greet.proto">>], [N || #{name := N} <- Files]),
    %% 不生成代码
    ?assertNot(exists(Config, "src/pb/greet_pb.erl")).

dep_proto_dirs(Config) ->
    Dir = ?config(dir, Config),
    %% types.proto 只在"依赖"的 priv/proto 里
    ok = file:rename(filename:join(Dir, "third_party"), filename:join(Dir, "dep_priv_proto")),
    C0 = ctx(Config),
    C = C0#{config := [], dep_proto_dirs := [filename:join(Dir, "dep_priv_proto")]},
    ?assertEqual({ok, compiled}, rbg_compile:compile(C, false)).

errors(Config) ->
    ok = write(?config(dir, Config), "proto/bad.proto", <<"syntax = \"proto3\"; message B { int32 a = 1; int32 b = 1; }">>),
    {error, Lines} = rbg_compile:compile(ctx(Config), false),
    ?assertMatch(["bad.proto:1:" ++ _], [unicode:characters_to_list(L) || L <- Lines]),
    %% 出错时不写清单
    ?assertNot(filelib:is_regular(rbg_compile:manifest_path(ctx(Config)))).

no_protos(Config) ->
    {ok, compiled} = rbg_compile:compile(ctx(Config), false),
    ok = file:del_dir_r(filename:join(?config(dir, Config), "proto")),
    ?assertEqual({ok, no_protos}, rbg_compile:compile(ctx(Config), false)),
    ?assertNot(exists(Config, "src/pb/greet_pb.erl")),
    ?assertNot(filelib:is_dir(filename:join(?config(dir, Config), "src/pb"))).
