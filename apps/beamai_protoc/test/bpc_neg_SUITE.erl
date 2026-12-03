-module(bpc_neg_SUITE).
-moduledoc """
负面用例（M3-06）：`test/neg/*.case` 里每个用例都是一小组 .proto 加上 protoc 36.2 的
实际输出，我们的诊断必须**逐行相同**（顺序、位置、措辞、退出码）。

用例格式：

```
// rule: CheckEnumValueUniqueness/duplicate-number
// expect: main.proto:5:10: "x" is already defined in "p.A".
// expect: main.proto:2:1: warning: Import dep.proto is unused.
// expect-exit: 1
// known-diff: <理由>            （可选；有它时用下面的 ours 行代替 expect 行）
// ours: main.proto:5:10: ...
//--- main.proto
syntax = "proto3";
...
//--- dep.proto
...
```

"Import X is unused." 警告的先后在 protoc 里取决于哈希表的遍历顺序（不确定），
比较时把这些行排序后放在最后，其余行仍逐行比对。

第一个 `//---` 文件是被编译的文件，其余是它的依赖。expect 行由
`test/neg/gen.sh` 用 protoc 生成（不需要 protoc 也能跑本套件）。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([cases/1]).
-export([parse_case/1, run_case/2]).

all() -> [cases].

init_per_suite(Config) ->
    Dir = filename:join(code:lib_dir(beamai_protoc), "test/neg"),
    Dir2 = case filelib:is_dir(Dir) of
               true -> Dir;
               false -> filename:join([filename:dirname(code:which(?MODULE)), "neg"])
           end,
    case filelib:wildcard(filename:join(Dir2, "*.case")) of
        [] -> {skip, "no negative cases found"};
        Files -> [{case_files, Files} | Config]
    end.

end_per_suite(_Config) ->
    ok.

cases(Config) ->
    Files = ?config(case_files, Config),
    Priv = ?config(priv_dir, Config),
    Results = [{filename:basename(F), catch run_case(parse_case(F), Priv)} || F <- Files],
    Bad = [{N, R} || {N, R} <- Results, R =/= ok],
    ct:pal("~p cases, ~p failing", [length(Results), length(Bad)]),
    [ct:pal("~ts~n~p", [N, R]) || {N, R} <- Bad],
    ?assertEqual([], [N || {N, _} <- Bad]).

%%--------------------------------------------------------------------

-doc "解析用例文件：返回 `#{expect, exit, files => [{Name, Src}]}`。".
parse_case(Path) ->
    {ok, Bin} = file:read_file(Path),
    Lines = binary:split(Bin, <<"\n">>, [global]),
    {Header, Body} = lists:splitwith(fun(L) -> not is_file_marker(L) end, Lines),
    Meta = lists:foldl(fun header/2, #{expect => [], ours => [], exit => 0}, Header),
    Files = split_files(Body),
    Expect = case maps:is_key(known_diff, Meta) of
                 true -> lists:reverse(maps:get(ours, Meta));
                 false -> lists:reverse(maps:get(expect, Meta))
             end,
    Meta#{expect := Expect, files => Files}.

header(<<"// expect: ", L/binary>>, M) -> M#{expect := [L | maps:get(expect, M)]};
header(<<"// ours: ", L/binary>>, M) -> M#{ours := [L | maps:get(ours, M)]};
header(<<"// expect-exit: ", L/binary>>, M) -> M#{exit := binary_to_integer(string:trim(L))};
header(<<"// known-diff: ", L/binary>>, M) -> M#{known_diff => L};
header(_, M) -> M.

is_file_marker(<<"//--- ", _/binary>>) -> true;
is_file_marker(_) -> false.

split_files([]) -> [];
split_files([<<"//--- ", Name/binary>> | Rest]) ->
    {Src, More} = lists:splitwith(fun(L) -> not is_file_marker(L) end, Rest),
    [{string:trim(Name), iolist_to_binary(lists:join(<<"\n">>, Src))} | split_files(More)].

-doc "跑一个用例：一致返回 `ok`，否则返回 `{mismatch, Ours, Expected}`。".
run_case(#{files := [{Main, _} | _] = Files, expect := Expect, exit := Exit}, Priv) ->
    Dir = filename:join(Priv, "neg_" ++ integer_to_list(erlang:unique_integer([positive]))),
    try
        [begin
             P = filename:join(Dir, N),
             ok = filelib:ensure_dir(P),
             ok = file:write_file(P, Src)
         end || {N, Src} <- Files],
        {Code, Diags} = case bpc_front:compile([Main], #{include_paths => [Dir]}) of
                            {ok, _, Ds} -> {0, Ds};
                            {error, Ds} -> {1, Ds}
                        end,
        Ours = [bpc_diag:format(D) || D <- Diags],
        case {normalize(Ours), Code} =:= {normalize(Expect), Exit} of
            true -> ok;
            false -> {mismatch, #{ours => Ours, exit => Code},
                      #{expected => Expect, exit => Exit}}
        end
    after
        file:del_dir_r(Dir)
    end.

%% unused import 警告：protoc 按哈希集合遍历，先后不确定
normalize(Lines) ->
    {Unused, Rest} = lists:partition(fun is_unused_import/1, Lines),
    Rest ++ lists:sort(Unused).

is_unused_import(L) ->
    binary:match(iolist_to_binary(L), <<"warning: Import ">>) =/= nomatch andalso
        binary:match(iolist_to_binary(L), <<" is unused.">>) =/= nomatch.
