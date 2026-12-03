# beamai_grpc

Erlang/OTP 上的 gRPC 实现，包含自己的 Protocol Buffers 编译器。

- **protobuf**：支持 proto2、proto3、Edition 2023、Edition 2024；提供 rebar3 插件，下游 `rebar3 compile` 时直接编译 `.proto`。
- **gRPC**：按 grpc/grpc 现行协议文档实现；服务端基于 cowboy，客户端基于 gun。

要求 OTP 28 及以上，rebar3 3.25 及以上。

## 结构

| app | 职责 |
|---|---|
| [beamai_protobuf](apps/beamai_protobuf) | protobuf 运行时 |
| [beamai_protoc](apps/beamai_protoc) | .proto 编译器 |
| [rebar3_beamai_grpc](apps/rebar3_beamai_grpc) | rebar3 插件 |
| [beamai_grpc](apps/beamai_grpc) | gRPC 公共库 |
| [beamai_grpc_server](apps/beamai_grpc_server) | gRPC 服务端（cowboy） |
| [beamai_grpc_client](apps/beamai_grpc_client) | gRPC 客户端（gun） |

设计稿在 [designs/](designs/00-overview.md)，任务在 [tasks/](tasks/README.md)。

示例：[examples/helloworld](examples/helloworld)（生成代码）、[examples/route_guide](examples/route_guide)（四种调用的
服务端与客户端）。从 grpcbox 迁移见 [docs/grpcbox-migration.md](docs/grpcbox-migration.md)。互通（grpc-go）与基准：
`test/interop/run.sh`、`test/bench/run.sh`，结果见 [designs/bench-grpc.md](designs/bench-grpc.md)。

## 开发

```sh
rebar3 compile
rebar3 check                          # xref + dialyzer + eunit + ct
rebar3 as ci compile                  # 告警即失败
scripts/fetch-refs.sh --with-protoc   # 拉参考资料、google/rpc proto、protoc（测试用）
```

## 许可证

Apache-2.0。编译器参照 [gpb](https://github.com/tomas-abrahamsson/gpb) 的结构从零编写，不包含 gpb 代码；gpb（LGPL-2.1）只作为测试依赖用于对拍编解码结果，不进入任何 app 的运行时依赖。gRPC 层参考了 [grpcbox](https://github.com/tsloughter/grpcbox)（Apache-2.0）。
