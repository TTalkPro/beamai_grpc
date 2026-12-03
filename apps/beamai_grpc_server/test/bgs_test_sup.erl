-module(bgs_test_sup).
-moduledoc "测试用监督者：把 `beamai_grpc_server:child_spec/2` 嵌进去（`bgs_SUITE:child_spec`）。".
-behaviour(supervisor).
-export([init/1]).

init(Specs) -> {ok, {#{strategy => one_for_one}, Specs}}.
