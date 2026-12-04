-module(beamai_protoc_cli).
-moduledoc """
命令行 `beamai_protoc`（designs/protoc.md §9），参数风格向 protoc 靠拢：

```
beamai_protoc [选项] FILE.proto...
  -IDIR, -I DIR, --proto_path=DIR   import 查找目录（可多次）
  --erl_out=DIR                     .erl 输出目录（缺省 .）
  --hrl_out=DIR                     .hrl 输出目录（缺省同 --erl_out）
  --grpc_out=server,client          生成 gRPC 桩（写到 --erl_out）
  --descriptor_set_out=FILE         写 FileDescriptorSet（与 protoc 同格式）
  --module_name_prefix=S --module_name_suffix=S --module_name=by_file|by_package
  --msg_format=maps|records|native_records  --oneof=tagged|flat  --no_json
  --no_unknown  --experimental_editions
  --fatal_warnings  --version  -h, --help
```

诊断按 protoc 的格式写到 stderr；有错退出码 1，参数错误 2。

同一 escript 也是 protoc 插件 `protoc-gen-beamai`：以 `protoc-gen-beamai` 的名字运行（软链，
`rebar3 escriptize` 会建好 `_build/default/bin/protoc-gen-beamai`）、设环境变量
`BEAMAI_PROTOC_PLUGIN=1`、或只给一个参数 `--plugin` 时，读 stdin 的 `CodeGeneratorRequest`、
写 stdout 的 `CodeGeneratorResponse`。

由 `rebar3 escriptize` 打成 escript（`_build/default/bin/beamai_protoc`）。escript 里内置的
.proto 在归档里，启动时解到 `$XDG_CACHE_HOME/beamai_protoc/<版本>/proto` 再用。
""".

-export([main/1, run/1]).

-doc "escript 入口。".
-spec main([string()]) -> no_return().
main(Args) ->
    ok = ensure_builtin_protos(),
    case plugin_mode(Args) of
        true -> bpc_plugin:main([]);
        false -> erlang:halt(run(Args))
    end.

%% 插件模式要显式进入（protoc 调插件不带参数，也不设特别的环境）：
%% - 按 protoc 的惯例以 `protoc-gen-beamai` 的名字运行（软链 / 拷贝；`rebar3 escriptize` 会在
%%   `_build/default/bin/` 建好这个软链）；
%% - 环境变量 `BEAMAI_PROTOC_PLUGIN=1`；
%% - 唯一的参数 `--plugin`（给包装脚本用）。
%% 不按 stdin 是不是管道猜：没有参数、stdin 是管道时照常报 "Missing input file."。
plugin_mode([]) ->
    filename:rootname(filename:basename(escript:script_name())) =:= "protoc-gen-beamai"
        orelse lists:member(os:getenv("BEAMAI_PROTOC_PLUGIN"), ["1", "true"]);
plugin_mode(["--plugin"]) -> true;
plugin_mode(_) -> false.

-doc "执行一次，返回退出码（测试用）。".
-spec run([string()]) -> 0 | 1 | 2.
run(Args) ->
    case parse_args(Args, #{include_paths => [], files => []}) of
        help -> io:put_chars(usage()), 0;
        version -> io:format("beamai_protoc ~s~n", [vsn()]), 0;
        {error, Msg} -> io:format(standard_error, "~ts~n~ts", [Msg, usage()]), 2;
        {ok, #{files := []}} -> io:format(standard_error, "Missing input file.~n", []), 2;
        {ok, #{files := Files} = Opts} -> compile(lists:reverse(Files), maps:remove(files, Opts))
    end.

compile(Files, Opts0) ->
    Opts = Opts0#{include_paths := lists:reverse(maps:get(include_paths, Opts0)), return_warnings => true},
    case beamai_protoc:compile_files(Files, Opts) of
        {ok, _Outs, Warns} ->
            print(Warns),
            0;
        {error, Errors, Warns} ->
            print(Errors ++ Warns),
            1
    end.

print(Diags) ->
    [io:format(standard_error, "~ts~n", [beamai_protoc:format_error(D)]) || D <- Diags],
    ok.

parse_args([], Acc) -> {ok, Acc};
parse_args(["-h" | _], _) -> help;
parse_args(["--help" | _], _) -> help;
parse_args(["--version" | _], _) -> version;
parse_args(["-I", Dir | R], Acc) -> parse_args(R, inc(Dir, Acc));
parse_args(["-I" ++ Dir | R], Acc) when Dir =/= "" -> parse_args(R, inc(Dir, Acc));
parse_args(["--" ++ Opt | R], Acc) ->
    case option(string:split(Opt, "=")) of
        {ok, F} -> parse_args(R, F(Acc));
        error -> {error, io_lib:format("Unknown flag: --~ts", [Opt])}
    end;
parse_args(["-" ++ _ = A | _], _) -> {error, io_lib:format("Unknown flag: ~ts", [A])};
parse_args([File | R], #{files := Fs} = Acc) -> parse_args(R, Acc#{files := [File | Fs]}).

inc(Dir, #{include_paths := Is} = Acc) -> Acc#{include_paths := [Dir | Is]}.

option(["proto_path", D]) -> {ok, fun(A) -> inc(D, A) end};
option(["erl_out", D]) -> set(out_erl, D);
option(["hrl_out", D]) -> set(out_hrl, D);
option(["descriptor_set_out", F]) -> set(descriptor_set_out, F);
option(["module_name_prefix", S]) -> set(module_name_prefix, S);
option(["module_name_suffix", S]) -> set(module_name_suffix, S);
option(["module_name", "by_file"]) -> set(module_name, by_file);
option(["module_name", "by_package"]) -> set(module_name, by_package);
option(["oneof", "tagged"]) -> set(oneof, tagged);
option(["oneof", "flat"]) -> set(oneof, flat);
option(["msg_format", "maps"]) -> set(msg_format, maps);
option(["msg_format", "records"]) -> set(msg_format, records);
option(["msg_format", "native_records"]) -> set(msg_format, native_records);
option(["grpc_out", Which]) ->
    Ks = [case K of "server" -> server; "client" -> client end
          || K <- string:lexemes(Which, ","), K =:= "server" orelse K =:= "client"],
    case Ks of
        [] -> error;
        _ -> set(grpc, Ks)
    end;
option(["no_json"]) -> set(json, false);
option(["no_unknown"]) -> set(preserve_unknown, false);
option(["experimental_editions"]) -> set(experimental_editions, true);
option(["fatal_warnings"]) -> set(warnings_as_errors, true);
option(_) -> error.

set(K, V) -> {ok, fun(A) -> A#{K => V} end}.

usage() ->
    "Usage: beamai_protoc [OPTION] PROTO_FILES\n"
    "  -IPATH, --proto_path=PATH   Directory to search for imports (may repeat).\n"
    "  --erl_out=DIR               Output directory for .erl files (default .).\n"
    "  --hrl_out=DIR               Output directory for .hrl files (default --erl_out).\n"
    "  --grpc_out=server,client    Also generate gRPC behaviour / client stubs.\n"
    "  --descriptor_set_out=FILE   Write a FileDescriptorSet (protoc format).\n"
    "  --module_name_prefix=S      Prefix for generated module names.\n"
    "  --module_name_suffix=S      Suffix for generated module names (default _pb).\n"
    "  --module_name=by_file|by_package\n"
    "  --oneof=tagged|flat         Oneof representation (default tagged).\n"
    "  --msg_format=maps|records|native_records\n"
    "                              Message representation (default maps; records are\n"
    "                              converted at the public API boundary).\n"
    "  --no_json                   Do not generate to_json / from_json.\n"
    "  --no_unknown                Drop unknown fields when decoding.\n"
    "  --experimental_editions     Allow edition UNSTABLE.\n"
    "  --fatal_warnings            Treat warnings as errors.\n"
    "  --version, -h/--help\n".

vsn() ->
    _ = application:load(beamai_protoc),
    {ok, V} = application:get_key(beamai_protoc, vsn),
    V.

%% escript 里内置 .proto 在归档里，file 模块读不到：解到缓存目录
ensure_builtin_protos() ->
    Builtin = bpc_imports:builtin_dir(),
    case filelib:is_dir(Builtin) of
        true -> ok;
        false ->
            Cache = filename:join([filename:basedir(user_cache, "beamai_protoc"), vsn(), "proto"]),
            Marker = filename:join(Cache, "google/protobuf/descriptor.proto"),
            case filelib:is_regular(Marker) of
                true -> ok;
                false -> extract(Cache)
            end,
            application:set_env(beamai_protoc, builtin_proto_dir, Cache)
    end.

extract(Cache) ->
    {ok, Sections} = escript:extract(escript:script_name(), []),
    Archive = proplists:get_value(archive, Sections),
    %% 由 rebar.config 的 escript_incl_extra 放进归档
    Prefix = "beamai_protobuf/priv/proto/",
    {ok, Files} = zip:extract(Archive, [memory, {file_filter, fun(F) -> lists:prefix(Prefix, element(2, F)) end}]),
    [begin
         Out = filename:join(Cache, lists:nthtail(length(Prefix), Name)),
         ok = filelib:ensure_dir(Out),
         ok = file:write_file(Out, Bin)
     end || {Name, Bin} <- Files],
    ok.
