-module(beamai_protoc).
-moduledoc """
编译器对外接口（designs/protoc.md §9）。

```erlang
beamai_protoc:compile_file("proto/helloworld.proto", [{include_paths, ["proto"]},
                                                       {out_erl, "src"}]).
```

选项（proplist 或 map）：

- `include_paths`：import 的查找目录（内置的 WKT / descriptor 目录总在最后）；
  被编译文件所在目录不在其中时自动补上；
- `out_erl`、`out_hrl`：输出目录，缺省为 `.`，`out_hrl` 缺省同 `out_erl`；
- `module_name_prefix`、`module_name_suffix`、`module_name`（`by_file` | `by_package`）；
- `oneof`（`tagged` | `flat`）、`preserve_unknown`（缺省 true）；
- `msg_format`（`maps` 缺省 | `records` | `native_records`），record 只在公共 API 边界出现；
- `experimental_editions`、`warnings_as_errors`；
- `descriptor_set_out`：把被编译文件的 FileDescriptorSet 写到这个文件（与 protoc 同格式）；
- `grpc`：生成 gRPC 桩，`[server, client]` 的子集，或 `[{server, true}, {client, true}]` 的写法，
  `true` 等于两个都要（缺省不生成）；桩写到 `out_erl`；
- `code`：`false` 时不写 .erl / .hrl（只要 `descriptor_set_out` 时用）；
- `return_warnings`：成功时返回 `{ok, Outputs, Warnings}`。

`google/protobuf` 下自举进 beamai_protobuf 的文件（descriptor 与 WKT）不再生成，
引用它们的代码直接调用 `google_protobuf_*_pb`。
""".

-export([compile_file/2, compile_files/2, parse/2, format_error/1]).

-export_type([output/0]).

-type output() :: #{proto := file:filename(), erl := file:filename() | none,
                    hrl := file:filename() | none, module := module(), deps := [binary()],
                    grpc := [file:filename()], imports := [file:filename()]}.
%% imports：这个文件传递 import 到的全部文件的磁盘路径（不含自己），供增量编译判断

-doc "编译一个 .proto 文件。".
-spec compile_file(file:filename(), list() | map()) ->
    {ok, [output()]} | {ok, [output()], [bpc_diag:diag()]} | {error, [bpc_diag:diag()], [bpc_diag:diag()]}.
compile_file(Path, Opts) ->
    compile_files([Path], Opts).

-doc "编译多个 .proto 文件（共享解析结果）。".
-spec compile_files([file:filename()], list() | map()) ->
    {ok, [output()]} | {ok, [output()], [bpc_diag:diag()]} | {error, [bpc_diag:diag()], [bpc_diag:diag()]}.
compile_files(Paths, Opts0) ->
    Opts = opts(Opts0),
    case front(Paths, Opts) of
        {error, Errors, Warns} -> {error, Errors, Warns};
        {ok, Names, Result, Warns} ->
            case maps:get(warnings_as_errors, Opts, false) andalso Warns =/= [] of
                true -> {error, Warns, []};
                false ->
                    Outs = [output(N, P, Result, Opts) || {N, P} <- lists:zip(Names, Paths)],
                    ok = descriptor_set(Names, Result, Opts),
                    case maps:get(return_warnings, Opts, false) of
                        true -> {ok, Outs, Warns};
                        false -> {ok, Outs}
                    end
            end
    end.

-doc "只编译到 IR（FileDescriptorProto 形态的 map），供插件和反射使用。".
-spec parse(file:filename(), list() | map()) -> {ok, map()} | {error, [bpc_diag:diag()]}.
parse(Path, Opts0) ->
    Opts = opts(Opts0),
    case front([Path], Opts) of
        {ok, [Name], #{irs := Irs}, _} -> {ok, maps:get(Name, Irs)};
        {error, Errors, _} -> {error, Errors}
    end.

-doc "诊断格式化成 protoc 风格的一行。".
-spec format_error(bpc_diag:diag()) -> unicode:chardata().
format_error(D) -> bpc_diag:format(D).

%%--------------------------------------------------------------------

opts(L) when is_list(L) ->
    maps:from_list([case X of {K, V} -> {K, V}; K -> {K, true} end || X <- L]);
opts(M) when is_map(M) -> M.

front(Paths, Opts) ->
    Incs0 = [unicode:characters_to_list(I) || I <- maps:get(include_paths, Opts, [])],
    %% 被编译文件不在任何 include 目录下时，把它所在的目录补进来
    Incs = lists:foldl(fun(P, Acc) ->
                               case bpc_imports:name_for_path(P, Acc) of
                                   {ok, _} -> Acc;
                                   error -> Acc ++ [filename:dirname(filename:absname(P))]
                               end
                       end, Incs0, Paths),
    Names = [begin {ok, N} = bpc_imports:name_for_path(P, Incs), N end || P <- Paths],
    FOpts = maps:with([experimental_editions], Opts),
    case bpc_front:compile(Names, FOpts#{include_paths => Incs}) of
        {ok, Result, Warns} -> {ok, Names, Result, Warns};
        {error, Diags} -> {error, bpc_diag:errors(Diags), bpc_diag:warnings(Diags)}
    end.

output(Name, Path, #{irs := Irs} = Result, Opts) ->
    GOpts = maps:with([module_name_prefix, module_name_suffix, module_name, oneof,
                       preserve_unknown, json, msg_format], Opts),
    Deps = maps:get(dependency, maps:get(Name, Irs)),
    Base = #{proto => Path, deps => Deps, grpc => [], imports => imports(Name, Result)},
    case lists:member(Name, bpc_gen_erl:bootstrapped()) orelse maps:get(code, Opts, true) =:= false of
        true ->
            Base#{erl => none, hrl => none,
                  module => bpc_gen_erl:module_name(Name, maps:get(Name, Irs), GOpts)};
        false ->
            #{module := Mod, erl := Erl, hrl := Hrl} = bpc_gen_erl:generate(Name, Result, GOpts),
            ErlDir = maps:get(out_erl, Opts, "."),
            HrlDir = maps:get(out_hrl, Opts, ErlDir),
            ErlPath = filename:join(ErlDir, atom_to_list(Mod) ++ ".erl"),
            HrlPath = filename:join(HrlDir, atom_to_list(Mod) ++ ".hrl"),
            ok = filelib:ensure_dir(ErlPath),
            ok = filelib:ensure_dir(HrlPath),
            ok = write_if_changed(ErlPath, Erl),
            ok = write_if_changed(HrlPath, Hrl),
            Stubs = case grpc_which(Opts) of
                        [] -> [];
                        Which ->
                            Model = bpc_gen_erl:model(Name, Result, GOpts#{descriptor => none}),
                            [begin
                                 P = filename:join(ErlDir, atom_to_list(SMod) ++ ".erl"),
                                 ok = write_if_changed(P, Text),
                                 P
                             end || {SMod, Text} <- bpc_gen_grpc:generate(Model, Which)]
                    end,
            Base#{erl => ErlPath, hrl => HrlPath, module => Mod, grpc => Stubs}
    end.

grpc_which(Opts) ->
    case maps:get(grpc, Opts, []) of
        false -> [];
        true -> [server, client];
        L when is_list(L) ->
            [K || K <- [server, client],
                  lists:member(K, L) orelse proplists:get_value(K, [X || X <- L, is_tuple(X)]) =:= true]
    end.

%% 传递 import 闭包（磁盘路径）
imports(Name, #{files := Files}) ->
    Closure = closure([Name], Files, []) -- [Name],
    lists:sort([unicode:characters_to_list(maps:get(path, maps:get(N, Files))) || N <- Closure,
                                                                                  is_map_key(N, Files)]).

closure([], _Files, Acc) -> Acc;
closure([N | Rest], Files, Acc) ->
    case lists:member(N, Acc) of
        true -> closure(Rest, Files, Acc);
        false ->
            Deps = case Files of #{N := #{deps := D}} -> D; #{} -> [] end,
            closure(Deps ++ Rest, Files, [N | Acc])
    end.

%% 内容没变就不写，避免下游无谓地重新编译
write_if_changed(Path, Data) ->
    Bin = iolist_to_binary(Data),
    case file:read_file(Path) of
        {ok, Bin} -> ok;
        _ -> file:write_file(Path, Bin)
    end.

descriptor_set(Names, #{irs := Irs}, Opts) ->
    case maps:find(descriptor_set_out, Opts) of
        error -> ok;
        {ok, Out} ->
            Files = [bpc_gen_descriptor:to_msg(maps:get(N, Irs)) || N <- Names],
            Bin = google_protobuf_descriptor_pb:encode_msg(#{file => Files},
                                                           'google.protobuf.FileDescriptorSet'),
            ok = filelib:ensure_dir(Out),
            file:write_file(Out, Bin)
    end.
