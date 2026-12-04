# beamai_grpc

English | [中文](README.md)

gRPC for Erlang/OTP, with its own Protocol Buffers compiler.

Requires OTP 28+ and rebar3 3.25+.

## Features

**protobuf**

- Compiler: proto2, proto3, Edition 2023 / 2024 (2026 enabled by default). Descriptors match protoc byte for byte, and
  diagnostics match protoc line for line.
- Generated code: encode / decode / merge / verify, JSON mapping, text format. Messages are `maps` (default) or `records`.
- A rebar3 plugin (compiles `.proto` files and generates gRPC stubs during `rebar3 compile`) and a `protoc` plugin,
  `protoc-gen-beamai`.
- Conformance: all 5648 binary + JSON cases and all 909 text format cases pass.

**gRPC** (follows the current protocol documents in grpc/grpc)

- Server (cowboy): all four call types, pull-style stream handles with backpressure in both directions, deadlines,
  cancellation, compression, error details, interceptors, auth, telemetry, graceful shutdown, TLS, connection age
  limits, grpc-web.
- Client (gun): name resolution (`dns:///`, `ipv4:`, `ipv6:`, `unix:`, pluggable), service config from DNS TXT records,
  load balancing with pick_first / round_robin / weighted_round_robin (pluggable), retries and hedging, transparent
  retry, wait-for-ready, keepalive and too_many_pings, GOAWAY handling, precise send backpressure.
- Built-in services: health, reflection (v1 / v1alpha), channelz, ORCA load reports (including out-of-band).
- Observability: binary logging (same file format as grpc-go), channelz, telemetry events.
- Interop: the interop test cases pass against grpc-go in both directions; grpcurl works.

Not planned: xDS, ALTS; server-initiated PING and ping strikes (they need changes to cowboy, see
designs/grpc-server.md §12).

## Layout

| app | role |
|---|---|
| [beamai_protobuf](apps/beamai_protobuf) | protobuf runtime |
| [beamai_protoc](apps/beamai_protoc) | .proto compiler |
| [rebar3_beamai_grpc](apps/rebar3_beamai_grpc) | rebar3 plugin |
| [beamai_grpc](apps/beamai_grpc) | shared gRPC library |
| [beamai_grpc_server](apps/beamai_grpc_server) | gRPC server (cowboy) |
| [beamai_grpc_client](apps/beamai_grpc_client) | gRPC client (gun) |

Design documents are in [designs/](designs/00-overview.md) and tasks in [tasks/](tasks/README.md), both in Chinese.
Changes: [CHANGELOG.en.md](CHANGELOG.en.md).

Examples: [examples/helloworld](examples/helloworld) (generated code) and [examples/route_guide](examples/route_guide)
(server and client for all four call types). Migrating from grpcbox: [docs/grpcbox-migration.en.md](docs/grpcbox-migration.en.md).
Interop (grpc-go) and benchmarks: `test/interop/run.sh`, `test/bench/run.sh`; results in
[designs/bench-grpc.md](designs/bench-grpc.md).

## Usage

Not on hex yet; use git dependencies (`git_subdir`):

```erlang
{plugins, [
    {rebar3_beamai_grpc,
     {git_subdir, "https://github.com/TTalkPro/beamai_grpc.git", {branch, "main"}, "apps/rebar3_beamai_grpc"}}
]}.
{deps, [
    {beamai_grpc_server,
     {git_subdir, "https://github.com/TTalkPro/beamai_grpc.git", {branch, "main"}, "apps/beamai_grpc_server"}}
]}.
{provider_hooks, [{pre, [{compile, {protobuf, compile}}]}]}.
{beamai_protoc, [{protos, ["proto"]}, {grpc, [{server, true}, {client, true}]}]}.
```

The full set of options is in [designs/rebar3-plugin.md](designs/rebar3-plugin.md) §1.

About dependencies: the client uses a fork of gun, [TTalkPro/gun](https://github.com/TTalkPro/gun) (tag `2.8.0-patch`),
which adds two things upstream does not have: the HTTP/2 option `notify_goaway`, which reports GOAWAY frames to the
connection owner (patch `patches/gun-2.8.0-notify-goaway.patch`), and `local_buffer_size` in `stream_info`, used for
send backpressure (patch `patches/gun-stream-info-local-buffer-size.patch`). That tag needs cowlib's master branch,
which cowboy then uses as well (the commit is pinned in `rebar.lock`). The packages cannot go to hex until these two
git dependencies are resolved.

## Development

```sh
rebar3 compile
rebar3 check                          # eunit + ct + proper + dialyzer + xref
rebar3 as ci compile                  # warnings as errors
scripts/bootstrap.sh --check          # generated modules for built-in protos are up to date
scripts/fetch-refs.sh --with-protoc   # fetch reference material, google/rpc protos and protoc (for tests)
test/interop/run.sh self              # interop (this repo's server + client; go-client / go-server against grpc-go)
```

## License

Apache-2.0. The compiler was written from scratch following the structure of
[gpb](https://github.com/tomas-abrahamsson/gpb) and contains no gpb code; gpb (LGPL-2.1) is only a test dependency used
to cross-check encoding and decoding, and is not a runtime dependency of any app. The gRPC layer took
[grpcbox](https://github.com/tsloughter/grpcbox) (Apache-2.0) as a reference. The ORCA protos under `priv/proto/xds`
come from [cncf/xds](https://github.com/cncf/xds) (Apache-2.0).
