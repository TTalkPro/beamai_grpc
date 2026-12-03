-module(bpc_corpus_SUITE).
-moduledoc """
语料测试（M2-08）：用参考资料里的全部 .proto 检验语法器。

1. `parse_all`：protobuf 主干、grpc-proto、googleapis/google/rpc 下的每个 .proto 都能解析，没有错误。
2. `shape_vs_protoc`：对 protoc 能编译的文件，把我们的 AST 与 protoc 产出的
   FileDescriptorProto 对比"结构形状"——每个消息、字段（名字、编号、标量类型）、
   oneof、枚举值、扩展、rpc、保留范围 / 名字、扩展范围。用来确认语法器没有漏读或错读。
   descriptor 用 gpb 的 `gpb_descriptor`（test 档依赖）解码。

参考资料目录取 `BEAMAI_GRPC_REFS`，缺省 `~/.cache/beamai_grpc-refs`（`scripts/fetch-refs.sh --with-protoc`）。
目录或 protoc 不存在时跳过对应用例。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("gpb/descr_src/gpb_descriptor.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([parse_all/1, shape_vs_protoc/1]).

-define(MAX_FIELD_EXCLUSIVE, 536870912).

all() -> [parse_all, shape_vs_protoc].

init_per_suite(Config) ->
    Refs = case os:getenv("BEAMAI_GRPC_REFS") of
               false -> filename:join(os:getenv("HOME"), ".cache/beamai_grpc-refs");
               Dir -> Dir
           end,
    case filelib:is_dir(filename:join(Refs, "protobuf")) of
        false ->
            {skip, "reference corpus not found; run scripts/fetch-refs.sh"};
        true ->
            Roots = [filename:join(Refs, R) || R <- ["protobuf/src", "protobuf", "grpc-proto",
                                                     "googleapis"]],
            Files = lists:sort(
                      lists:append([filelib:wildcard(filename:join(Refs, P))
                                    || P <- ["protobuf/**/*.proto", "grpc-proto/**/*.proto",
                                             "googleapis/google/rpc/**/*.proto"]])),
            [{refs, Refs}, {roots, Roots}, {files, Files} | Config]
    end.

end_per_suite(_Config) ->
    ok.

%%--------------------------------------------------------------------

parse_all(Config) ->
    Files = ?config(files, Config),
    Bad = [{F, bpc_diag:format_all(bpc_diag:errors(Diags))}
           || F <- Files,
              {error, Diags} <- [bpc_parse:parse_file(F, #{experimental_editions => true})]],
    ct:pal("parsed ~p files, ~p failed", [length(Files), length(Bad)]),
    [ct:pal("~ts~n~ts", [F, E]) || {F, E} <- Bad],
    ?assertEqual([], Bad).

shape_vs_protoc(Config) ->
    Protoc = filename:join([?config(refs, Config), "bin", "protoc"]),
    case filelib:is_regular(Protoc) of
        false -> {skip, "protoc not found; run scripts/fetch-refs.sh --with-protoc"};
        true -> shape_vs_protoc(Protoc, Config)
    end.

shape_vs_protoc(Protoc, Config) ->
    Roots = ?config(roots, Config),
    Out = filename:join(?config(priv_dir, Config), "fds.pb"),
    Results = [compare(Protoc, Roots, Out, F) || F <- ?config(files, Config)],
    Compared = [F || {same, F} <- Results],
    Skipped = [F || {skipped, F} <- Results],
    Diffs = [D || {diff, _, _} = D <- Results],
    Unstable = [F || {unstable, F} <- Results],
    ct:pal("compared ~p files, protoc rejected ~p, edition UNSTABLE ~p, differing ~p",
           [length(Compared), length(Skipped), length(Unstable), length(Diffs)]),
    [ct:pal("protoc rejected: ~ts", [F]) || F <- Skipped],
    [ct:pal("~ts~n  only in ours:   ~p~n  only in protoc: ~p", [F, Ours, Theirs])
     || {diff, F, {Ours, Theirs}} <- Diffs],
    ?assertEqual([], Diffs),
    %% 防止比对整体失效（例如 protoc 全部失败）
    ?assert(length(Compared) > 150).

compare(Protoc, Roots, Out, File) ->
    Rel = relative(File, Roots),
    Cmd = lists:flatten(
            [Protoc, [[" -I", R] || R <- Roots], " --descriptor_set_out=", Out, " ", Rel,
             " >/dev/null 2>&1; echo $?"]),
    case string:trim(os:cmd(Cmd)) of
        "0" ->
            {ok, Bin} = file:read_file(Out),
            #'FileDescriptorSet'{file = [Fd]} = gpb_descriptor:decode_msg(Bin, 'FileDescriptorSet'),
            case bpc_parse:parse_file(File, #{experimental_editions => true}) of
                %% UNSTABLE 的语义还在上游变动（protoc 36.2 把 int32 报成 sfixed32），不比
                {ok, #{syntax := {edition, unstable}}, _} ->
                    {unstable, File};
                {ok, Ast, _} ->
                    Ours = lists:usort(ast_shape(Ast)),
                    Theirs = lists:usort(fd_shape(Fd)),
                    case Ours =:= Theirs of
                        true -> {same, File};
                        false -> {diff, File, {Ours -- Theirs, Theirs -- Ours}}
                    end
            end;
        _ ->
            {skipped, File}
    end.

%% 取最长的匹配根目录，得到 protoc 认的相对名。
relative(File, Roots) ->
    Matching = [R || R <- Roots, lists:prefix(R ++ "/", File)],
    Root = lists:last(lists:sort(fun(A, B) -> length(A) =< length(B) end, Matching)),
    lists:nthtail(length(Root) + 1, File).

%%--------------------------------------------------------------------
%% 我们的 AST → 形状

ast_shape(#{defs := Defs}) ->
    lists:flatmap(fun(D) -> ast_def(D, []) end, Defs).

ast_def(#{kind := message, name := N, body := Body}, Path) ->
    P = Path ++ [N],
    [{message, P} | lists:flatmap(fun(E) -> ast_elem(E, P) end, Body)];
ast_def(#{kind := enum, name := N, body := Body}, Path) ->
    P = Path ++ [N],
    [{enum, P} | lists:flatmap(fun(E) -> ast_enum_elem(E, P) end, Body)];
ast_def(#{kind := service, name := N, body := Body}, _Path) ->
    [{method, N, M, In, Out} || #{kind := rpc, name := M, input := #{stream := In},
                                  output := #{stream := Out}} <- Body];
ast_def(#{kind := extend, body := Body}, Path) ->
    lists:flatmap(fun(F) -> ast_ext(F, Path) end, Body).

ast_elem(#{kind := field, name := N, number := Num, type := T}, P) ->
    [{field, P, N, Num, ast_type(T)}];
ast_elem(#{kind := group, name := N, number := Num} = G, P) ->
    [{field, P, string:lowercase(N), Num, named} | ast_def(G#{kind := message}, P)];
ast_elem(#{kind := oneof, name := N, body := Body}, P) ->
    [{oneof, P, N} | lists:flatmap(fun(E) -> ast_elem(E, P) end, Body)];
ast_elem(#{kind := extensions, ranges := Rs}, P) ->
    [{ext_range, P, S, ast_end(E)} || {S, E} <- Rs];
ast_elem(#{kind := reserved, ranges := Rs}, P) ->
    [{reserved, P, S, ast_end(E)} || {S, E} <- Rs];
ast_elem(#{kind := reserved, names := Ns}, P) ->
    [{reserved_name, P, N} || #{name := N} <- Ns];
ast_elem(#{kind := K} = D, P) when K =:= message; K =:= enum; K =:= extend ->
    ast_def(D, P);
ast_elem(#{kind := option}, _P) ->
    [].

ast_ext(#{kind := field, name := N, number := Num}, P) ->
    [{ext, P, N, Num}];
ast_ext(#{kind := group, name := N, number := Num} = G, P) ->
    [{ext, P, string:lowercase(N), Num} | ast_def(G#{kind := message}, P)].

ast_enum_elem(#{kind := enum_value, name := N, number := Num}, P) ->
    [{enum_value, P, N, Num}];
ast_enum_elem(#{kind := reserved, ranges := Rs}, P) ->
    [{reserved, P, S, ast_end(E)} || {S, E} <- Rs];
ast_enum_elem(#{kind := reserved, names := Ns}, P) ->
    [{reserved_name, P, N} || #{name := N} <- Ns];
ast_enum_elem(#{kind := option}, _P) ->
    [].

ast_type({scalar, T}) -> T;
ast_type(_) -> named.

%% 显式写到上限与写 max 等价
ast_end(max) -> max;
ast_end(536870911) -> max;
ast_end(2147483647) -> max;
ast_end(E) -> E.

%%--------------------------------------------------------------------
%% protoc 的 descriptor → 形状

fd_shape(#'FileDescriptorProto'{message_type = Ms, enum_type = Es, service = Ss,
                                extension = Xs}) ->
    lists:flatmap(fun(M) -> fd_msg(M, []) end, Ms)
        ++ lists:flatmap(fun(E) -> fd_enum(E, []) end, Es)
        ++ lists:flatmap(fun fd_service/1, Ss)
        ++ [fd_ext(X, []) || X <- Xs].

fd_msg(#'DescriptorProto'{options = #'MessageOptions'{map_entry = true}}, _Path) ->
    [];
fd_msg(#'DescriptorProto'{name = N0, field = Fs, nested_type = Ns, enum_type = Es,
                          extension = Xs, oneof_decl = Os, extension_range = XRs,
                          reserved_range = RRs, reserved_name = RNs}, Path) ->
    P = Path ++ [b(N0)],
    [{message, P}]
        ++ [{field, P, b(N), Num, fd_type(T)}
            || #'FieldDescriptorProto'{name = N, number = Num, type = T} <- Fs]
        ++ [{oneof, P, b(O)} || {I, #'OneofDescriptorProto'{name = O}} <- enumerate(Os),
                                not synthetic_oneof(I, Fs)]
        ++ [{ext_range, P, S, fd_end(E)} || #'DescriptorProto.ExtensionRange'{start = S, 'end' = E} <- XRs]
        ++ [{reserved, P, S, fd_end(E)} || #'DescriptorProto.ReservedRange'{start = S, 'end' = E} <- RRs]
        ++ [{reserved_name, P, b(R)} || R <- RNs]
        ++ [fd_ext(X, P) || X <- Xs]
        ++ lists:flatmap(fun(M) -> fd_msg(M, P) end, Ns)
        ++ lists:flatmap(fun(E) -> fd_enum(E, P) end, Es).

fd_enum(#'EnumDescriptorProto'{name = N0, value = Vs, reserved_range = RRs,
                               reserved_name = RNs}, Path) ->
    P = Path ++ [b(N0)],
    [{enum, P}]
        ++ [{enum_value, P, b(N), Num} || #'EnumValueDescriptorProto'{name = N, number = Num} <- Vs]
        %% 枚举的保留范围在 descriptor 里是闭区间
        ++ [{reserved, P, S, enum_end(E)}
            || #'EnumDescriptorProto.EnumReservedRange'{start = S, 'end' = E} <- RRs]
        ++ [{reserved_name, P, b(R)} || R <- RNs].

fd_service(#'ServiceDescriptorProto'{name = S, method = Ms}) ->
    [{method, b(S), b(N), CS =:= true, SS =:= true}
     || #'MethodDescriptorProto'{name = N, client_streaming = CS, server_streaming = SS} <- Ms].

fd_ext(#'FieldDescriptorProto'{name = N, number = Num}, P) ->
    {ext, P, b(N), Num}.

%% proto3 optional 合成的 oneof：只含一个 proto3_optional 字段
synthetic_oneof(I, Fs) ->
    case [F || #'FieldDescriptorProto'{oneof_index = OI} = F <- Fs, OI =:= I] of
        [#'FieldDescriptorProto'{proto3_optional = true}] -> true;
        _ -> false
    end.

enumerate(L) -> lists:zip(lists:seq(0, length(L) - 1), L).

fd_type(T) ->
    case T of
        'TYPE_MESSAGE' -> named; 'TYPE_ENUM' -> named; 'TYPE_GROUP' -> named;
        _ -> list_to_atom(string:lowercase(lists:nthtail(5, atom_to_list(T))))
    end.

%% message 的范围在 descriptor 里是半开区间；"max" 写法对应 536870912 或 2^31-1（message_set）
fd_end(?MAX_FIELD_EXCLUSIVE) -> max;
fd_end(2147483647) -> max;
fd_end(E) -> E - 1.

enum_end(2147483647) -> max;
enum_end(E) -> E.

b(S) -> unicode:characters_to_binary(S).
