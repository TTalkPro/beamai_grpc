-module(rbg_prv_descriptor).
-moduledoc """
`rebar3 protobuf descriptor [--output FILE]`：每个 app 的 .proto 写成一个 FileDescriptorSet，
缺省 `_build/<profile>/beamai_protoc/<app>.binpb`。
""".
-behaviour(provider).

-export([init/1, do/1, format_error/1]).


-spec init(term()) -> {ok, term()}.
init(State) ->
    P = providers:create([{name, descriptor}, {namespace, protobuf}, {module, ?MODULE}, {bare, true},
                          {deps, [{default, app_discovery}]},
                          {example, "rebar3 protobuf descriptor"},
                          {short_desc, "Write a FileDescriptorSet for the .proto files."},
                          {desc, "Write the FileDescriptorSet (protoc format) of each app's .proto files."},
                          {opts, [{output, $o, "output", string, "Output file (single app only)."}]}]),
    {ok, rebar_state:add_provider(State, P)}.

-spec do(term()) -> {ok, term()} | {error, term()}.
do(State) ->
    {Args, _} = rebar_state:command_parsed_args(State),
    run(rbg_prv:apps(State), proplists:get_value(output, Args), State).

run([], _Out, State) -> {ok, State};
run([App | Rest], Out0, State) ->
    #{base_dir := Base, app := Name} = Ctx = rbg_prv:ctx(State, App),
    Out = case Out0 of
              undefined -> filename:join([Base, "beamai_protoc", atom_to_list(Name) ++ ".binpb"]);
              _ -> Out0
          end,
    case rbg_compile:descriptor(Ctx, Out) of
        ok ->
            rbg_prv:info("Wrote ~ts", [Out]),
            run(Rest, Out0, State);
        {error, ["no .proto files found"]} -> run(Rest, Out0, State);
        {error, Lines} -> {error, {?MODULE, Lines}}
    end.

-spec format_error(term()) -> iolist().
format_error(Lines) when is_list(Lines) -> lists:join("\n", Lines);
format_error(Other) -> io_lib:format("~p", [Other]).
