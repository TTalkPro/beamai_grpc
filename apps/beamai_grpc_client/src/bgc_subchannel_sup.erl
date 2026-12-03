-module(bgc_subchannel_sup).
-moduledoc "subchannel 的监督者（simple_one_for_one，temporary：崩了由 channel 重建）。".
-behaviour(supervisor).
-export([start_link/0, start_subchannel/4, init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() -> supervisor:start_link(?MODULE, []).

-spec start_subchannel(pid(), pid(), bgc_resolver:address(), map()) -> supervisor:startchild_ret().
start_subchannel(Sup, Channel, Addr, Opts) -> supervisor:start_child(Sup, [Channel, Addr, Opts]).

init([]) ->
    {ok, {#{strategy => simple_one_for_one, intensity => 10, period => 10},
          [#{id => subchannel, start => {bgc_subchannel, start_link, []}, restart => temporary,
             shutdown => 5000}]}}.
