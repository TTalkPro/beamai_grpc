-module(bpc_imports).
-moduledoc """
找文件、解析文件：给 `bpc_front` 用的工具。

- 查找顺序：用户给的 include 路径依次查，最后查内置的 `beamai_protobuf/priv/proto`
  （WKT、descriptor.proto、google/rpc）。
- 文件名（descriptor 里的 `name`）是相对于 include 根的路径，例如 `<<"foo/bar.proto">>`。

import 图的遍历、成环检测在 `bpc_front` 里做：protoc 是在构建一个文件时才去加载并构建
它的依赖，诊断的先后顺序取决于这个过程，所以两件事放在一起。
""".

-export([dirs/1, find/2, parse/3, builtin_dir/0, name_for_path/2]).

-export_type([files/0, entry/0]).

-type entry() :: #{name := binary(),
                   path := file:filename_all(),
                   ast := bpc_parse:ast(),
                   deps := [binary()]}.
-type files() :: #{binary() => entry()}.

-define(DESCRIPTOR, <<"google/protobuf/descriptor.proto">>).

-doc "内置 .proto 目录（`beamai_protobuf/priv/proto`）。".
-spec builtin_dir() -> file:filename_all().
builtin_dir() ->
    case application:get_env(beamai_protoc, builtin_proto_dir) of
        {ok, D} -> D;
        undefined -> builtin_dir_default()
    end.

%% 应用环境 builtin_proto_dir 可以改（escript 把内置 .proto 解到缓存目录后用）
builtin_dir_default() ->
    case code:priv_dir(beamai_protobuf) of
        {error, bad_name} ->
            %% 未作为应用加载时（例如直接从源码树跑）按相对位置找
            filename:join([filename:dirname(code:which(?MODULE)), "..", "..",
                           "beamai_protobuf", "priv", "proto"]);
        Dir ->
            filename:join(Dir, "proto")
    end.

-doc """
把磁盘路径换算成 import 名：取第一个包含它的 include 路径的相对部分。
都不包含时返回 `error`。
""".
-spec name_for_path(file:filename_all(), [file:filename_all()]) -> {ok, binary()} | error.
name_for_path(Path, IncludePaths) ->
    Abs = filename:absname(Path),
    Matches = [lists:nthtail(length(D) + 1, Abs)
               || I <- IncludePaths,
                  D <- [filename:absname(I)],
                  lists:prefix(D ++ "/", Abs)],
    case Matches of
        [] -> error;
        _ -> {ok, unicode:characters_to_binary(hd(lists:sort(fun(A, B) -> length(A) =< length(B) end,
                                                              Matches)))}
    end.

-doc "查找路径：选项 `include_paths` 加上内置目录。".
-spec dirs(map()) -> [file:filename()].
dirs(Opts) ->
    [unicode:characters_to_list(D) || D <- maps:get(include_paths, Opts, [])] ++ [builtin_dir()].

-doc "解析一个文件。选项：`experimental_editions`。".
-spec parse(binary(), file:filename_all(), map()) ->
    {ok, entry(), [bpc_diag:diag()]} | {error, [bpc_diag:diag()]}.
parse(Name, Path, Opts) ->
    case bpc_parse:parse_file(Path, #{name => Name,
                                      experimental_editions =>
                                          maps:get(experimental_editions, Opts, false)}) of
        {ok, Ast, Warns} ->
            {ok, #{name => Name, path => Path, ast => Ast,
                   deps => [D || #{path := D} <- maps:get(imports, Ast)]}, Warns};
        {error, _} = E ->
            E
    end.

-doc "在查找路径里找 import 名对应的文件；找不到返回 `false`。".
-spec find(binary(), [file:filename()]) -> file:filename() | false.
find(Name, Dirs) ->
    Rel = unicode:characters_to_list(Name),
    case [P || D <- Dirs, P <- [filename:join(D, Rel)], filelib:is_regular(P)] of
        [P | _] -> P;
        [] -> false
    end.
