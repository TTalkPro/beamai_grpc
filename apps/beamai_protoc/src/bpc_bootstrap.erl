-module(bpc_bootstrap).
-moduledoc """
自举（designs/protoc.md §8.5）：用本编译器生成 `beamai_protobuf` 里提交的
descriptor 与 WKT 模块（`google_protobuf_*_pb`）。

- 还没有 `google_protobuf_descriptor_pb` 时（第一轮），先生成一个不带 `descriptor/0`
  内容的版本并在内存里加载，再用它编码所有文件的 descriptor，生成正式版本；
- `check` 模式不写文件，只与已提交的版本比较（`scripts/bootstrap.sh --check`，CI 用）。
""".

-export([run/2, run_rpc/2, run_server/2, main/1]).

-doc """
命令行入口：`main([\"write\" | \"check\", ProtobufDir])`，或再加一个 `GrpcDir`：
同时生成 `beamai_grpc` 用的 `google_rpc_*_pb`（`run_rpc/2`）；再加一个 `ServerDir`：
同时生成 `beamai_grpc_server` 用的 health / reflection 模块（`run_server/2`）。
""".
-spec main([string()]) -> no_return().
main([Mode, OutDir]) ->
    finish(run(list_to_atom(Mode), OutDir));
main([Mode, OutDir, GrpcDir]) ->
    case run(list_to_atom(Mode), OutDir) of
        ok -> finish(run_rpc(list_to_atom(Mode), GrpcDir));
        Err -> finish(Err)
    end;
main([Mode, OutDir, GrpcDir, ServerDir]) ->
    M = list_to_atom(Mode),
    finish(first_error([fun() -> run(M, OutDir) end, fun() -> run_rpc(M, GrpcDir) end,
                        fun() -> run_server(M, ServerDir) end])).

first_error([]) -> ok;
first_error([F | Fs]) ->
    case F() of
        ok -> first_error(Fs);
        Err -> Err
    end.

finish(ok) -> halt(0);
finish({error, Why}) -> io:format(standard_error, "~ts~n", [Why]), halt(1).

-define(RPC_FILES, [{<<"google/rpc/code.proto">>, "google_rpc_"}, {<<"google/rpc/status.proto">>, "google_rpc_"},
                    {<<"google/rpc/error_details.proto">>, "google_rpc_"},
                    {<<"grpc/binlog/v1/binarylog.proto">>, "grpc_binlog_v1_"},
                    {<<"xds/data/orca/v3/orca_load_report.proto">>, "xds_data_orca_v3_"},
                    {<<"xds/service/orca/v3/orca.proto">>, "xds_service_orca_v3_"}]).

-doc """
生成 `beamai_grpc` 提交的 `google_rpc_<基名>_pb`（`google.rpc.Status` 与 error_details，
grpc-common.md §1 `bg_error`）、`grpc_binlog_v1_binarylog_pb`（binary logging，designs/binlog.md）与 ORCA 的
`xds_data_orca_v3_orca_load_report_pb` / `xds_service_orca_v3_orca_pb`（designs/orca.md）。它们依赖已有的 `google_protobuf_*_pb`，不需要两轮。
""".
-spec run_rpc(write | check, file:filename()) -> ok | {error, iodata()}.
run_rpc(Mode, OutDir) ->
    Inc = bpc_imports:builtin_dir(),
    Files = [F || {F, _} <- ?RPC_FILES],
    {ok, Result, _} = bpc_front:compile(Files, #{include_paths => [Inc]}),
    Outs = [bpc_gen_erl:generate(F, Result, #{module_name_prefix => P}) || {F, P} <- ?RPC_FILES],
    emit(Mode, OutDir, Outs).

-define(SERVER_FILES, [{<<"grpc/health/v1/health.proto">>, "grpc_health_v1_"},
                       {<<"grpc/reflection/v1/reflection.proto">>, "grpc_reflection_v1_"},
                       {<<"grpc/reflection/v1alpha/reflection.proto">>, "grpc_reflection_v1alpha_"},
                       {<<"grpc/channelz/v1/channelz.proto">>, "grpc_channelz_v1_"}]).

-doc """
生成 `beamai_grpc_server` 提交的内置服务模块：`grpc_health_v1_health_pb`、
`grpc_reflection_v1_reflection_pb`、`grpc_reflection_v1alpha_reflection_pb`（grpc-server.md §9）、
`grpc_channelz_v1_channelz_pb`（designs/channelz.md）。
proto 取自 grpc-proto，随 `beamai_protobuf` 的内置 proto 分发。
""".
-spec run_server(write | check, file:filename()) -> ok | {error, iodata()}.
run_server(Mode, OutDir) ->
    Inc = bpc_imports:builtin_dir(),
    Files = [F || {F, _} <- ?SERVER_FILES],
    {ok, Result, _} = bpc_front:compile(Files, #{include_paths => [Inc]}),
    Outs = [bpc_gen_erl:generate(F, Result, #{module_name_prefix => P}) || {F, P} <- ?SERVER_FILES],
    emit(Mode, OutDir, Outs).

-doc "生成到 OutDir（`write`），或与 OutDir 里的现有文件比较（`check`）。".
-spec run(write | check, file:filename()) -> ok | {error, iodata()}.
run(Mode, OutDir) ->
    Files = bpc_gen_erl:bootstrapped(),
    Inc = bpc_imports:builtin_dir(),
    {ok, Result, _} = bpc_front:compile(Files, #{include_paths => [Inc]}),
    case bpc_gen_descriptor:available() of
        true -> ok;
        false ->
            %% 第一轮：先有一个能编码 descriptor 的模块
            #{erl := Erl0} = bpc_gen_erl:generate(<<"google/protobuf/descriptor.proto">>, Result,
                                                  #{descriptor => none}),
            load(Erl0)
    end,
    Outs = [bpc_gen_erl:generate(F, Result, #{}) || F <- Files],
    emit(Mode, OutDir, Outs).

emit(Mode, OutDir, Outs) ->
    case Mode of
        write ->
            [ok = file:write_file(filename:join(OutDir, atom_to_list(M) ++ ".erl"), Erl)
             || #{module := M, erl := Erl} <- Outs],
            ok;
        check ->
            Diff = [atom_to_list(M) || #{module := M, erl := Erl} <- Outs,
                                       file:read_file(filename:join(OutDir, atom_to_list(M) ++ ".erl"))
                                           =/= {ok, iolist_to_binary(Erl)}],
            case Diff of
                [] -> ok;
                _ -> {error, ["bootstrap modules out of date: ", lists:join(", ", Diff)]}
            end
    end.

load(Erl) ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "bpc_bootstrap_" ++ os:getpid()),
    ok = filelib:ensure_path(Dir),
    try
        Src = filename:join(Dir, "google_protobuf_descriptor_pb.erl"),
        ok = file:write_file(Src, Erl),
        {ok, Mod, Bin} = compile:file(Src, [binary, return_errors]),
        {module, Mod} = code:load_binary(Mod, Src, Bin),
        ok
    after
        file:del_dir_r(Dir)
    end.
