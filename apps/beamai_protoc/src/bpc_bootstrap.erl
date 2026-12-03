-module(bpc_bootstrap).
-moduledoc """
自举（designs/protoc.md §8.5）：用本编译器生成 `beamai_protobuf` 里提交的
descriptor 与 WKT 模块（`google_protobuf_*_pb`）。

- 还没有 `google_protobuf_descriptor_pb` 时（第一轮），先生成一个不带 `descriptor/0`
  内容的版本并在内存里加载，再用它编码所有文件的 descriptor，生成正式版本；
- `check` 模式不写文件，只与已提交的版本比较（`scripts/bootstrap.sh --check`，CI 用）。
""".

-export([run/2, main/1]).

-doc "命令行入口：`main([\"write\" | \"check\", OutDir])`。".
-spec main([string()]) -> no_return().
main([Mode, OutDir]) ->
    case run(list_to_atom(Mode), OutDir) of
        ok -> halt(0);
        {error, Why} -> io:format(standard_error, "~ts~n", [Why]), halt(1)
    end.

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
