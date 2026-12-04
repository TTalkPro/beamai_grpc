# beamai_protoc

English | [中文](README.md)

.proto compiler: proto2, proto3, Edition 2023/2024 (2026 enabled by default), producing Erlang modules.

Design (Chinese): [protoc.md](../../designs/protoc.md)

API: `beamai_protoc:compile_file/2`, `compile_files/2`, `parse/2`.

Command line: after `rebar3 escriptize`, run
`_build/default/bin/beamai_protoc -I proto --erl_out=src proto/foo.proto`; `--help` lists all options.

Message representation: `maps` by default. `--msg_format=records` generates Erlang records
(`-record('pkg.Msg', {...})`), converted to and from maps at the public API boundary; unknown fields and extensions go
into the `'$unknown'` / `'$extensions'` fields. `--msg_format=native_records` generates native records in Erlang's
experimental syntax (`-record #'pkg.Msg'{}`). This is experimental: OTP 28 cannot compile it, and it has not been
checked on an OTP that implements EEP 79.

protoc plugin: when the escript runs under the name `protoc-gen-beamai` it switches to plugin mode (`rebar3 escriptize`
creates the symlink `_build/default/bin/protoc-gen-beamai`; setting `BEAMAI_PROTOC_PLUGIN=1` also works). The plugin
declares support for proto3 `optional` and editions (`EDITION_PROTO2` to `EDITION_2026`).

```sh
rebar3 escriptize
protoc -I proto --plugin=protoc-gen-beamai=_build/default/bin/protoc-gen-beamai \
  --beamai_out=grpc=both:src proto/helloworld.proto
```
