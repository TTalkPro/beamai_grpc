-module(beamai_grpc_client_sup).
-moduledoc """
顶层监督者（designs/grpc-client.md §1）：每个 channel 一个 `bgc_channel_sup` 子树，子 id 是
channel 名字。`beamai_grpc_client:start_channel/3` / `stop_channel/1` 往这里加减。
""".
-behaviour(supervisor).
-export([start_link/0, init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) -> {ok, {#{strategy => one_for_one, intensity => 10, period => 10}, []}}.
