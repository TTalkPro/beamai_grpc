-module(rbg_compile).
-moduledoc """
插件的核心（designs/rebar3-plugin.md §3、§4）：一个 app 的 .proto 编译、增量判断、清单、
clean、descriptor。不调用 rebar3 的 API，provider 只负责取配置、打日志。

配置（app 的 `rebar.config` 里 `{beamai_protoc, [...]}`）：

- `protos`：源目录（相对 app），缺省 `["proto"]`，递归找 `*.proto`；
- `include_paths`：缺省等于 `protos`；之后依次是各依赖的 `priv/proto`、内置目录；
- `out_erl` / `out_hrl`：缺省 `"src/pb"` / `"include"`；
- `module_name_prefix`、`module_name_suffix`、`module_name`、`oneof`、`json`、
  `preserve_unknown`、`msg_format`、`experimental_editions`：原样交给 `beamai_protoc`；
- `grpc`：`[{server, boolean()}, {client, boolean()}]`，缺省两个都生成（有 service 时）。

增量：清单 `<base_dir>/beamai_protoc/<app>.manifest` 记录插件版本、选项哈希，以及每个
.proto 的输出和传递 import 的**内容哈希**（不用 mtime：秒级精度下同一秒内的修改会漏判）。
任一条件成立就重编 app 的全部 .proto（同一次编译共享解析结果）：清单不存在、插件版本或
选项变了、.proto 增删、某个输入的内容变了、某个输出不在了。不再产生的旧输出会被删掉。
""".

-export([compile/2, clean/1, descriptor/2, manifest_path/1]).

-export_type([ctx/0]).

-type ctx() :: #{app := atom(), dir := file:filename(), base_dir := file:filename(),
                 config := list(), dep_proto_dirs := [file:filename()],
                 plugin_vsn := string(), log := fun((info | warn, string(), list()) -> ok)}.

-define(MANIFEST_VSN, 1).

%%====================================================================

-doc "编译（必要时）。返回 `{ok, compiled | up_to_date | no_protos}` 或 `{error, Lines}`。".
-spec compile(ctx(), boolean()) -> {ok, compiled | up_to_date | no_protos} | {error, [unicode:chardata()]}.
compile(#{dir := Dir} = Ctx, Force) ->
    Protos = find_protos(Ctx),
    Old = read_manifest(Ctx),
    case Protos of
        [] ->
            delete_outputs(all_outputs(Old), Dir),
            delete_manifest(Ctx),
            {ok, no_protos};
        _ ->
            Hash = opts_hash(Ctx),
            case not Force andalso up_to_date(Old, Protos, Hash, Ctx) of
                true -> {ok, up_to_date};
                false -> do_compile(Protos, Old, Hash, Ctx)
            end
    end.

do_compile(Protos, Old, Hash, #{dir := Dir, log := Log} = Ctx) ->
    Opts = compile_opts(Ctx),
    case beamai_protoc:compile_files(Protos, Opts#{return_warnings => true}) of
        {ok, Outs, Warns} ->
            [Log(warn, "~ts", [beamai_protoc:format_error(W)]) || W <- Warns],
            Entries = maps:from_list([{rel(P, Dir), entry(O, Dir)} || #{proto := P} = O <- Outs]),
            New = #{vsn => ?MANIFEST_VSN, plugin_vsn => maps:get(plugin_vsn, Ctx), hash => Hash,
                    entries => Entries},
            delete_outputs(all_outputs(Old) -- all_outputs(New), Dir),
            ok = write_manifest(Ctx, New),
            Log(info, "Compiled ~b .proto file(s) for ~ts", [length(Protos), maps:get(app, Ctx)]),
            {ok, compiled};
        {error, Errors, Warns} ->
            {error, [beamai_protoc:format_error(D) || D <- Errors ++ Warns]}
    end.

entry(#{erl := Erl, hrl := Hrl, grpc := Stubs, imports := Imports, proto := P}, Dir) ->
    Outputs = [rel(F, Dir) || F <- [Erl, Hrl | Stubs], F =/= none],
    Inputs = [P | Imports],
    #{outputs => Outputs, inputs => maps:from_list([{abs(I, Dir), file_hash(abs(I, Dir))} || I <- Inputs])}.

up_to_date(none, _Protos, _Hash, _Ctx) -> false;
up_to_date(#{vsn := ?MANIFEST_VSN, plugin_vsn := V, hash := H, entries := Es}, Protos, Hash,
           #{plugin_vsn := V, dir := Dir}) when H =:= Hash ->
    lists:sort([rel(P, Dir) || P <- Protos]) =:= lists:sort(maps:keys(Es))
        andalso lists:all(fun(#{outputs := Outs, inputs := Ins}) ->
                                  lists:all(fun(O) -> filelib:is_regular(abs(O, Dir)) end, Outs)
                                      andalso lists:all(fun({F, Hs}) -> file_hash(F) =:= Hs end, maps:to_list(Ins))
                          end, maps:values(Es));
up_to_date(_, _Protos, _Hash, _Ctx) -> false.

-doc "按清单删除生成物和清单本身；返回删掉的文件数。".
-spec clean(ctx()) -> {ok, non_neg_integer()}.
clean(#{dir := Dir} = Ctx) ->
    Outs = all_outputs(read_manifest(Ctx)),
    delete_outputs(Outs, Dir),
    delete_manifest(Ctx),
    {ok, length(Outs)}.

-doc "把 app 的全部 .proto 的 FileDescriptorSet 写到 Out（不生成代码）。".
-spec descriptor(ctx(), file:filename()) -> ok | {error, [unicode:chardata()]}.
descriptor(Ctx, Out) ->
    case find_protos(Ctx) of
        [] -> {error, ["no .proto files found"]};
        Protos ->
            Opts = (compile_opts(Ctx))#{code => false, descriptor_set_out => Out},
            case beamai_protoc:compile_files(Protos, Opts) of
                {ok, _} -> ok;
                {error, Errors, Warns} -> {error, [beamai_protoc:format_error(D) || D <- Errors ++ Warns]}
            end
    end.

-doc "清单文件位置。".
-spec manifest_path(ctx()) -> file:filename().
manifest_path(#{base_dir := Base, app := App}) ->
    filename:join([Base, "beamai_protoc", atom_to_list(App) ++ ".manifest"]).

%%====================================================================

cfg(Key, Default, #{config := C}) -> proplists:get_value(Key, C, Default).

proto_dirs(#{dir := Dir} = Ctx) ->
    [abs(D, Dir) || D <- cfg(protos, ["proto"], Ctx)].

find_protos(Ctx) ->
    lists:usort(lists:append([filelib:wildcard(filename:join(D, "**/*.proto")) || D <- proto_dirs(Ctx),
                                                                                   filelib:is_dir(D)])).

compile_opts(#{dir := Dir} = Ctx) ->
    Incs = [abs(I, Dir) || I <- cfg(include_paths, cfg(protos, ["proto"], Ctx), Ctx)]
        ++ maps:get(dep_proto_dirs, Ctx, []),
    Grpc = [K || K <- [server, client], proplists:get_value(K, cfg(grpc, [], Ctx), true) =:= true],
    Pass = maps:from_list([{K, V} || {K, V} <- maps:get(config, Ctx),
                                     lists:member(K, [module_name_prefix, module_name_suffix, module_name,
                                                      oneof, json, preserve_unknown, msg_format,
                                                      experimental_editions])]),
    Pass#{include_paths => Incs,
          out_erl => abs(cfg(out_erl, "src/pb", Ctx), Dir),
          out_hrl => abs(cfg(out_hrl, "include", Ctx), Dir),
          grpc => Grpc}.

opts_hash(Ctx) ->
    Opts = compile_opts(Ctx),
    erlang:phash2({maps:to_list(Opts), compiler_vsn()}).

compiler_vsn() ->
    _ = application:load(beamai_protoc),
    application:get_key(beamai_protoc, vsn).

all_outputs(none) -> [];
all_outputs(#{entries := Es}) -> lists:usort(lists:append([O || #{outputs := O} <- maps:values(Es)]));
all_outputs(_) -> [].

delete_outputs(Rels, Dir) ->
    [file:delete(abs(R, Dir)) || R <- Rels],
    %% 输出目录空了就一并删掉（只删空目录）
    [file:del_dir(D) || D <- lists:usort([filename:dirname(abs(R, Dir)) || R <- Rels])],
    ok.

read_manifest(Ctx) ->
    case file:consult(manifest_path(Ctx)) of
        {ok, [M]} when is_map(M) -> M;
        _ -> none
    end.

write_manifest(Ctx, M) ->
    P = manifest_path(Ctx),
    ok = filelib:ensure_dir(P),
    file:write_file(P, io_lib:format("~p.~n", [M])).

delete_manifest(Ctx) ->
    _ = file:delete(manifest_path(Ctx)),
    ok.

file_hash(F) ->
    case file:read_file(F) of
        {ok, B} -> crypto:hash(sha256, B);
        {error, _} -> missing
    end.

abs(P, Dir) -> filename:absname(P, Dir).

%% app 目录下的写相对路径（清单可随目录移动），之外的写绝对路径
rel(P, Dir) ->
    A = filename:absname(P),
    D = filename:absname(Dir) ++ "/",
    case lists:prefix(D, A) of
        true -> lists:nthtail(length(D), A);
        false -> A
    end.
