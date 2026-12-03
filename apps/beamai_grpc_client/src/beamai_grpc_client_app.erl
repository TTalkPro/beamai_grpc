-module(beamai_grpc_client_app).
-moduledoc "application callback：起 `beamai_grpc_client_sup`。".
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) -> beamai_grpc_client_sup:start_link().

stop(_State) -> ok.
