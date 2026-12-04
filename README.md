# beamai_grpc

[English](README.en.md) | 中文

Erlang/OTP 上的 gRPC 实现，包含自己的 Protocol Buffers 编译器。

要求 OTP 28 及以上，rebar3 3.25 及以上。

## 功能

**protobuf**

- 编译器：proto2、proto3、Edition 2023 / 2024（2026 缺省开），descriptor 与 protoc 逐字节一致，诊断与 protoc 逐行一致；
- 生成代码：编码 / 解码 / 合并 / 校验、JSON 映射、text format；消息表示 `maps`（缺省）或 `records`；
- rebar3 插件（`rebar3 compile` 时编译 `.proto` 并生成 gRPC 桩）、`protoc` 插件 `protoc-gen-beamai`；
- conformance：binary + JSON 5648 例、text format 909 例全过。

**gRPC**（按 grpc/grpc 现行协议文档实现）

- 服务端（cowboy）：四种调用、拉模式流句柄（收发都有背压）、deadline、取消、压缩、错误 details、拦截器、auth、
  telemetry、优雅停机、TLS、连接年龄上限、grpc-web；
- 客户端（gun）：名字解析（`dns:///`、`ipv4:`、`ipv6:`、`unix:`，可自定义）、DNS TXT 里的 service config、
  负载均衡 pick_first / round_robin / weighted_round_robin（可自定义）、重试与 hedging、透明重试、wait-for-ready、
  keepalive 与 too_many_pings、GOAWAY、精确的发送背压；
- 内置服务：health、reflection（v1 / v1alpha）、channelz、ORCA 负载报告（含 OOB）；
- 可观测性：binary logging（与 grpc-go 同格式）、channelz、telemetry 事件；
- 互通：与 grpc-go 的 interop 用例双向通过，grpcurl 可用。

不做：xDS、ALTS；服务端主动 PING / ping strike（要改 cowboy，见 designs/grpc-server.md §12）。

## 结构

| app | 职责 |
|---|---|
| [beamai_protobuf](apps/beamai_protobuf) | protobuf 运行时 |
| [beamai_protoc](apps/beamai_protoc) | .proto 编译器 |
| [rebar3_beamai_grpc](apps/rebar3_beamai_grpc) | rebar3 插件 |
| [beamai_grpc](apps/beamai_grpc) | gRPC 公共库 |
| [beamai_grpc_server](apps/beamai_grpc_server) | gRPC 服务端（cowboy） |
| [beamai_grpc_client](apps/beamai_grpc_client) | gRPC 客户端（gun） |

设计稿在 [designs/](designs/00-overview.md)，任务在 [tasks/](tasks/README.md)，变更记录见 [CHANGELOG.md](CHANGELOG.md)。

示例：[examples/helloworld](examples/helloworld)（生成代码）、[examples/route_guide](examples/route_guide)（四种调用的
服务端与客户端）。从 grpcbox 迁移见 [docs/grpcbox-migration.md](docs/grpcbox-migration.md)。互通（grpc-go）与基准：
`test/interop/run.sh`、`test/bench/run.sh`，结果见 [designs/bench-grpc.md](designs/bench-grpc.md)。

## 使用

还没有发到 hex，用 git 依赖（`git_subdir`）：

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

完整配置见 [designs/rebar3-plugin.md](designs/rebar3-plugin.md) §1。

依赖说明：客户端用 gun 的 fork [TTalkPro/gun](https://github.com/TTalkPro/gun)（tag `2.8.0-patch`），加了两处
上游没有的能力：HTTP/2 选项 `notify_goaway`（把 GOAWAY 告诉连接的 owner，补丁 `patches/gun-2.8.0-notify-goaway.patch`）
与 `stream_info` 返回 `local_buffer_size`（发送背压，补丁 `patches/gun-stream-info-local-buffer-size.patch`）。
这个 tag 要配 cowlib 的 master 分支，cowboy 也一起用它（`rebar.lock` 里钉了提交）。这两个 git 依赖解决之前不能发 hex。

## 开发

```sh
rebar3 compile
rebar3 check                          # eunit + ct + proper + dialyzer + xref
rebar3 as ci compile                  # 告警即失败
scripts/bootstrap.sh --check          # 内置 proto 生成的模块与仓库里的一致
scripts/fetch-refs.sh --with-protoc   # 拉参考资料、google/rpc proto、protoc（测试用）
test/interop/run.sh self              # 互通（本仓服务端 + 客户端；go-client / go-server 对 grpc-go）
```

## 许可证

Apache-2.0。编译器参照 [gpb](https://github.com/tomas-abrahamsson/gpb) 的结构从零编写，不包含 gpb 代码；gpb（LGPL-2.1）只作为测试依赖用于对拍编解码结果，不进入任何 app 的运行时依赖。gRPC 层参考了 [grpcbox](https://github.com/tsloughter/grpcbox)（Apache-2.0）。`priv/proto/xds` 下的 ORCA proto 取自 [cncf/xds](https://github.com/cncf/xds)（Apache-2.0）。
