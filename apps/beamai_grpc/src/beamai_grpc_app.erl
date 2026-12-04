-module(beamai_grpc_app).
-moduledoc false.
-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) -> beamai_grpc_sup:start_link().

stop(_State) -> ok.
