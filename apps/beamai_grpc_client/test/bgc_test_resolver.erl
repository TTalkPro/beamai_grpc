-module(bgc_test_resolver).
-moduledoc """
测试用解析器（scheme `bgctest`）：地址取自 `persistent_term` 的 `{bgc_test, addrs}`（`{error, R}` 时
解析失败），每次解析给 `{bgc_test, owner}` 发 `{resolved, Result}`。
""".
-behaviour(bgc_resolver).
-export([parse/1, resolve/2, dynamic/0]).

parse("bgctest:" ++ Name) -> {ok, Name};
parse(_) -> error.

resolve(_Name, _Opts) ->
    R = case persistent_term:get({bgc_test, addrs}) of
            {error, _} = E -> E;
            As -> {ok, As}
        end,
    persistent_term:get({bgc_test, owner}) ! {resolved, R},
    R.

dynamic() -> true.
