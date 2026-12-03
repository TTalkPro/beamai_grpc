-module(bgc_channel_sup).
-moduledoc """
一个 channel 的子树（one_for_all）：`bgc_subchannel_sup` 在前，`bgc_channel` 在后。channel
进程起来后到父监督者里找兄弟 `bgc_subchannel_sup`，由它起各地址的 subchannel。
""".
-behaviour(supervisor).
-export([start_link/3, init/1]).

-spec start_link(term(), [bgc_channel:address()], map()) -> supervisor:startlink_ret().
start_link(Name, Addrs, Opts) -> supervisor:start_link(?MODULE, {Name, Addrs, Opts}).

init({Name, Addrs, Opts}) ->
    {ok, {#{strategy => one_for_all, intensity => 5, period => 10},
          [#{id => subchannels, start => {bgc_subchannel_sup, start_link, []}, type => supervisor},
           #{id => channel, start => {bgc_channel, start_link, [Name, Addrs, Opts, self()]},
             shutdown => 5000}]}}.
