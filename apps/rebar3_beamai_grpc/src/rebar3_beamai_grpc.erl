-module(rebar3_beamai_grpc).
-moduledoc """
rebar3 插件入口。provider 在 M6 实现，见 designs/rebar3-plugin.md。
""".

-export([init/1]).

-spec init(State) -> {ok, State} when State :: term().
init(State) ->
    {ok, State}.
