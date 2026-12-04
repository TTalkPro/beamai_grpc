# rebar3_beamai_grpc

[English](README.en.md) | 中文

rebar3 插件：rebar3 compile 前编译 .proto，并生成 gRPC 服务 behaviour 与客户端桩。

设计：[rebar3-plugin.md](../../designs/rebar3-plugin.md)

```erlang
{plugins, [rebar3_beamai_grpc]}.
{provider_hooks, [{pre, [{compile, {protobuf, compile}}]},
                  {post, [{clean, {protobuf, clean}}]}]}.
{beamai_protoc, [{protos, ["proto"]}, {grpc, [{server, true}, {client, true}]}]}.
```

命令：`rebar3 protobuf compile [--force]`、`rebar3 protobuf clean`、`rebar3 protobuf descriptor [--output FILE]`。
示例：[examples/helloworld](../../examples/helloworld)、[examples/route_guide](../../examples/route_guide)。
