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
- `experimental_editions`、`warnings_as_errors`；
- `descriptor_set_out`：把被编译文件的 FileDescriptorSet 写到这个文件（与 protoc 同格式）；
- `return_warnings`：成功时返回 `{ok, Outputs, Warnings}`。

`google/protobuf` 下自举进 beamai_protobuf 的文件（descriptor 与 WKT）不再生成，
引用它们的代码直接调用 `google_protobuf_*_pb`。
""".

-export([compile_file/2, compile_files/2, parse/2, format_error/1]).

-export_type([output/0]).

-type output() :: #{proto := file:filename(), erl := file:filename() | none,
                    hrl := file:filename() | none, module := module(), deps := [binary()]}.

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
                       preserve_unknown], Opts),
    Deps = maps:get(dependency, maps:get(Name, Irs)),
    case lists:member(Name, bpc_gen_erl:bootstrapped()) of
        true ->
            #{proto => Path, erl => none, hrl => none, deps => Deps,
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
            #{proto => Path, erl => ErlPath, hrl => HrlPath, module => Mod, deps => Deps}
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
