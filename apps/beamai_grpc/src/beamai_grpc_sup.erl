-module(beamai_grpc_sup).
-moduledoc "应用的监督树：只有 channelz 的登记进程（`bg_channelz`）。".
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10},
          [#{id => bg_channelz, start => {bg_channelz, start_link, []}}]}}.
