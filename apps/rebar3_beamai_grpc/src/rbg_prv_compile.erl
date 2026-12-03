-module(rbg_prv_compile).
-moduledoc "`rebar3 protobuf compile`：见 `rbg_compile`。".
-behaviour(provider).

-export([init/1, do/1, format_error/1]).


-spec init(term()) -> {ok, term()}.
init(State) ->
    P = providers:create([{name, compile}, {namespace, protobuf}, {module, ?MODULE}, {bare, true},
                          {deps, [{default, app_discovery}]},
                          {example, "rebar3 protobuf compile"},
                          {short_desc, "Compile .proto files with beamai_protoc."},
                          {desc, "Generate Erlang modules (and gRPC stubs) from .proto files; incremental."},
                          {opts, [{force, $f, "force", {boolean, false}, "Recompile even if up to date."}]}]),
    {ok, rebar_state:add_provider(State, P)}.

-spec do(term()) -> {ok, term()} | {error, term()}.
do(State) ->
    {Args, _} = rebar_state:command_parsed_args(State),
    Force = proplists:get_value(force, Args, false),
    run(rbg_prv:apps(State), State, Force).

run([], State, _Force) -> {ok, State};
run([App | Rest], State, Force) ->
    case rbg_compile:compile(rbg_prv:ctx(State, App), Force) of
        {ok, _} -> run(Rest, State, Force);
        {error, Lines} -> {error, {?MODULE, Lines}}
    end.

-spec format_error(term()) -> iolist().
format_error(Lines) when is_list(Lines) -> lists:join("\n", Lines);
format_error(Other) -> io_lib:format("~p", [Other]).
