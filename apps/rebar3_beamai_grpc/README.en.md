# rebar3_beamai_grpc

English | [中文](README.md)

rebar3 plugin: compiles .proto files before `rebar3 compile` and generates gRPC service behaviours and client stubs.

Design (Chinese): [rebar3-plugin.md](../../designs/rebar3-plugin.md)

```erlang
{plugins, [rebar3_beamai_grpc]}.
{provider_hooks, [{pre, [{compile, {protobuf, compile}}]},
                  {post, [{clean, {protobuf, clean}}]}]}.
{beamai_protoc, [{protos, ["proto"]}, {grpc, [{server, true}, {client, true}]}]}.
```

Commands: `rebar3 protobuf compile [--force]`, `rebar3 protobuf clean`, `rebar3 protobuf descriptor [--output FILE]`.
Examples: [examples/helloworld](../../examples/helloworld), [examples/route_guide](../../examples/route_guide).
