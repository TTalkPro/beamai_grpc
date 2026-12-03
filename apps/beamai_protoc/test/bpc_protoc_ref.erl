-module(bpc_protoc_ref).
-moduledoc """
测试辅助：调用 protoc 产出参照 descriptor，并解码成与我们 IR 相同形状的 map。

解码器由 gpb（test 档依赖）现场编译最新的 `descriptor.proto` 得到，选项为
maps + strings_as_binaries + preserve_unknown_fields，模块名 `bpc_ref_descriptor`。
所以 protoc 的输出与我们的 IR 可以直接用 `=:=` 比较。

自定义选项在 protoc 的输出里是 `*Options` 消息的扩展字段，gpb 不认识它们，
放在 `'$unknown'` 里。
""".

-export([refs_dir/0, protoc/0, roots/0, ensure_decoder/0, descriptor_set/2, file/2,
         relative/2]).

-define(MOD, bpc_ref_descriptor).

-doc "参考资料目录：`BEAMAI_GRPC_REFS`，缺省 `~/.cache/beamai_grpc-refs`。".
refs_dir() ->
    case os:getenv("BEAMAI_GRPC_REFS") of
        false -> filename:join(os:getenv("HOME"), ".cache/beamai_grpc-refs");
        Dir -> Dir
    end.

-doc "protoc 路径；不存在返回 false。".
protoc() ->
    P = filename:join([refs_dir(), "bin", "protoc"]),
    case filelib:is_regular(P) of
        true -> P;
        false -> false
    end.

-doc "protoc 的 include 根目录（与语料测试一致）；`BPC_EXTRA_ROOT` 可再加一个（排在最前）。".
roots() ->
    Extra = case os:getenv("BPC_EXTRA_ROOT") of
                false -> [];
                Dir -> [Dir]
            end,
    Extra ++ [filename:join(refs_dir(), R) || R <- ["protobuf/src", "protobuf", "grpc-proto",
                                                    "googleapis"]].

-doc "编译并加载 `bpc_ref_descriptor`（幂等）。".
ensure_decoder() ->
    case code:is_loaded(?MOD) of
        {file, _} -> ok;
        false ->
            Src = filename:join(refs_dir(), "protobuf/src/google/protobuf/descriptor.proto"),
            {ok, Mod, Code, _Warns} =
                gpb_compile:file(Src, [binary, maps, strings_as_binaries,
                                       preserve_unknown_fields, use_packages, return_warnings,
                                       {module_name, atom_to_list(?MOD)},
                                       {i, filename:dirname(Src)}]),
            {module, Mod} = code:load_binary(Mod, "bpc_ref_descriptor.erl", Code),
            ok
    end.

-doc """
用 protoc 编译 `RelName`（相对于某个 include 根），返回解码后的 FileDescriptorSet map。
`Extra` 是附加参数（例如 `["--retain_options", "--include_imports"]`）。
""".
descriptor_set(RelName, Extra) ->
    ensure_decoder(),
    Out = filename:join(tmp_dir(), "ref.pb"),
    Cmd = lists:flatten([protoc(), [[" -I", R] || R <- roots()],
                         " --descriptor_set_out=", Out,
                         [[" ", E] || E <- Extra], " ", RelName, " 2>&1"]),
    Port = open_port({spawn, Cmd}, [exit_status, binary, stderr_to_stdout]),
    case collect(Port, <<>>) of
        {0, _} ->
            {ok, Bin} = file:read_file(Out),
            {ok, ?MOD:decode_msg(Bin, 'google.protobuf.FileDescriptorSet')};
        {_, Output} ->
            {error, Output}
    end.

-doc "只取目标文件本身的 FileDescriptorProto（`--retain_options`）。".
file(RelName, Extra) ->
    case descriptor_set(RelName, ["--retain_options" | Extra]) of
        {ok, #{file := Files}} -> {ok, lists:last(Files)};
        Err -> Err
    end.

-doc "取最长匹配的根目录，得到 protoc 认的相对名。".
relative(File, Roots) ->
    Matching = [R || R <- Roots, lists:prefix(R ++ "/", File)],
    Root = lists:last(lists:sort(fun(A, B) -> length(A) =< length(B) end, Matching)),
    lists:nthtail(length(Root) + 1, File).

collect(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect(Port, <<Acc/binary, D/binary>>);
        {Port, {exit_status, S}} -> {S, Acc}
    end.

tmp_dir() ->
    D = filename:join(case os:getenv("TMPDIR") of false -> "/tmp"; T -> T end,
                      "bpc_protoc_ref_" ++ os:getpid()),
    ok = filelib:ensure_path(D),
    D.
