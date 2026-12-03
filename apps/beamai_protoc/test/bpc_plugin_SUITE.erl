-module(bpc_plugin_SUITE).
-moduledoc """
protoc 插件模式（`protoc-gen-beamai`）：用 descriptor set 造一个 `CodeGeneratorRequest`，
跑插件，比对生成的代码与直接编译（`beamai_protoc:compile_files/2`）的一致；
插件参数（gRPC 桩、模块名、oneof、json）与错误处理。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [same_as_cli, grpc_stubs, options, bad_option].

%%--------------------------------------------------------------------

-define(PROTO, <<"syntax = \"proto3\"; package bp;
import \"dep.proto\";
enum E { E_UNSET = 0; E_ONE = 1; }
message M {
  string name = 1;
  repeated int32 nums = 2;
  map<string, string> attrs = 3;
  dep.D d = 4;
  oneof pick { int32 a = 5; string b = 6; }
  message Inner { bytes blob = 1; }
  Inner inner = 7;
}
service S { rpc Unary(M) returns (M); rpc Stream(stream M) returns (stream M); }
">>).
-define(DEP, <<"syntax = \"proto3\"; package dep;
message D { string id = 1; }
">>).

same_as_cli(Config) ->
    {Dir, Outs, Req} = setup(Config, [{"bp.proto", ?PROTO}, {"dep.proto", ?DEP}], []),
    {ok, Files} = bpc_plugin:generate(Req),
    ?assertEqual([<<"bp_pb.erl">>, <<"bp_pb.hrl">>], names(Files)),
    [O] = [O || O <- Outs, filename:basename(maps:get(proto, O)) =:= "bp.proto"],
    ?assertEqual([read(maps:get(erl, O))], content(Files, <<"bp_pb.erl">>)),
    ?assertEqual([read(maps:get(hrl, O))], content(Files, <<"bp_pb.hrl">>)),
    ?assertMatch(true, filelib:is_dir(Dir)).

grpc_stubs(Config) ->
    {_Dir, _Outs, Req0} = setup(Config, [{"bp.proto", ?PROTO}, {"dep.proto", ?DEP}], []),
    Req = Req0#{'parameter' => <<"grpc=both">>},
    {ok, Files} = bpc_plugin:generate(Req),
    ?assertEqual([<<"bp_pb.erl">>, <<"bp_pb.hrl">>, <<"bp_s_bhvr.erl">>, <<"bp_s_client.erl">>],
                 names(Files)).

options(Config) ->
    {_Dir, _Outs, Req0} = setup(Config, [{"bp.proto", ?PROTO}, {"dep.proto", ?DEP}], []),
    Req = Req0#{'parameter' => <<"module_name_prefix=foo_,module_name_suffix=_bar,no_json">>},
    {ok, Files} = bpc_plugin:generate(Req),
    ?assertEqual([<<"foo_bp_bar.erl">>, <<"foo_bp_bar.hrl">>], names(Files)),
    [Erl] = content(Files, <<"foo_bp_bar.erl">>),
    ?assertEqual(nomatch, binary:match(Erl, <<"from_json">>)).

bad_option(Config) ->
    {_Dir, _Outs, Req0} = setup(Config, [{"bp.proto", ?PROTO}, {"dep.proto", ?DEP}], []),
    Req = Req0#{'parameter' => <<"nope=1">>},
    ?assertMatch({error, _}, bpc_plugin:generate(Req)).

%%--------------------------------------------------------------------

%% 编译这些 .proto，同时写 descriptor set；用 descriptor set 造 CodeGeneratorRequest
setup(Config, Files, Opts) ->
    Dir = filename:join(?config(priv_dir, Config),
                        "p" ++ integer_to_list(erlang:unique_integer([positive]))),
    [ok = write(filename:join(Dir, N), Src) || {N, Src} <- Files],
    Desc = filename:join(Dir, "out.desc"),
    Paths = [filename:join(Dir, N) || {N, _} <- Files],
    {ok, Outs} = beamai_protoc:compile_files(Paths, [{include_paths, [Dir]}, {out_erl, Dir},
                                                    {descriptor_set_out, Desc} | Opts]),
    {ok, Bin} = file:read_file(Desc),
    Set = google_protobuf_descriptor_pb:decode_msg(Bin, 'google.protobuf.FileDescriptorSet'),
    Req = #{'file_to_generate' => [<<"bp.proto">>],
            'proto_file' => maps:get('file', Set),
            'parameter' => <<>>},
    {Dir, Outs, Req}.

write(Path, Src) ->
    ok = filelib:ensure_dir(Path),
    file:write_file(Path, Src).

names(Files) -> [maps:get('name', F) || F <- Files].

content(Files, Name) ->
    [maps:get('content', F) || F <- Files, maps:get('name', F) =:= Name].

read(Path) ->
    {ok, Bin} = file:read_file(Path),
    Bin.
