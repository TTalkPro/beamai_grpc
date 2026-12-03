-module(bpc_ir_compare).
-moduledoc """
测试辅助：用我们的前端为某个文件生成 IR，与 protoc 的 descriptor 比较。

`compare(RelName, Level)`：
- `Level = no_options`：两边都去掉 `options` 键再比；
- `Level = full`：完整比较。

两边都会去掉空的 `'$unknowns'`，非空的按字段号排序。
返回 `ok`、`{protoc_rejected, Output}`、`{ours_rejected, Diags}` 或 `{diff, [Diff]}`，
Diff 为 `{Path, Ours, Protoc}`。
""".

-export([ours/1, compare/2, normalize/2, diff/2]).

ours(RelName) ->
    Name = unicode:characters_to_binary(RelName),
    case bpc_front:compile([Name], #{include_paths => bpc_protoc_ref:roots(),
                                     experimental_editions => true}) of
        {ok, #{irs := Irs}, _Warnings} -> {ok, maps:get(Name, Irs)};
        {error, Diags} -> {error, bpc_diag:errors(Diags)}
    end.

compare(RelName, Level) ->
    case bpc_protoc_ref:file(RelName, []) of
        {error, Out} -> {protoc_rejected, Out};
        {ok, Ref} ->
            case ours(RelName) of
                {error, Diags} -> {ours_rejected, Diags};
                {ok, Ir} ->
                    case diff(normalize(Ir, Level), normalize(Ref, Level)) of
                        [] -> ok;
                        Ds -> {diff, Ds}
                    end
            end
    end.

normalize(M, Level) when is_map(M) ->
    %% 解码器按字段号收扩展范围内的字段，跨字段号的先后不保留；先后由
    %% descriptor_bytes_vs_protoc 的逐字节比较把关，这里按字段号（稳定）排序
    M1 = case maps:get('$unknowns', M, undefined) of
             [] -> maps:remove('$unknowns', M);
             undefined -> M;
             Us -> M#{'$unknowns' := lists:keysort(2, Us)}
         end,
    M2 = case Level of
             no_options -> maps:remove(options, M1);
             full -> M1
         end,
    maps:map(fun(_K, V) -> normalize(V, Level) end, M2);
normalize(L, Level) when is_list(L) ->
    [normalize(X, Level) || X <- L];
normalize(X, _) ->
    X.

diff(A, B) -> lists:reverse(diff(A, B, [], [])).

diff(A, A, _Path, Acc) -> Acc;
diff(A, B, Path, Acc) when is_map(A), is_map(B) ->
    Keys = lists:usort(maps:keys(A) ++ maps:keys(B)),
    lists:foldl(fun(K, Ac) ->
                        diff(maps:get(K, A, '$absent'), maps:get(K, B, '$absent'),
                             [K | Path], Ac)
                end, Acc, Keys);
diff(A, B, Path, Acc) when is_list(A), is_list(B), length(A) =:= length(B),
                           A =/= [], is_map(hd(A)) ->
    {_, Acc2} = lists:foldl(fun({X, Y}, {I, Ac}) ->
                                    {I + 1, diff(X, Y, [label(X, I) | Path], Ac)}
                            end, {0, Acc}, lists:zip(A, B)),
    Acc2;
diff(A, B, Path, Acc) ->
    [{lists:reverse(Path), A, B} | Acc].

label(#{name := N}, _I) -> N;
label(_, I) -> I.
