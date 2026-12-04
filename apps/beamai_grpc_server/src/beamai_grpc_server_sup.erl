-module(beamai_grpc_server_sup).
-moduledoc "应用的监督树：health 的状态 / 订阅进程、ORCA 记录表的拥有者（监听本身由 ranch 或宿主监督）。".
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10},
          [#{id => beamai_grpc_health, start => {beamai_grpc_health, start_link, []}},
           #{id => bgs_orca, start => {bgs_orca, start_link, []}}]}}.
