# beamai_grpc 总体设计

状态：草案（2026-12-02）
范围：Erlang/OTP 28 上的 Protocol Buffers 编译器 + 运行时 + gRPC 服务端 / 客户端。

## 1. 目标

1. **protobuf 编译器**：从零实现，支持 proto2、proto3、Edition 2023、Edition 2024、Edition 2026（UNSTABLE 走实验开关）。
   - 参照 gpb 的结构，但不复制代码。gpb 是 LGPL-2.1，本仓是 Apache-2.0，2026-12-02 已定为参照重写。
   - 带 rebar3 插件：下游项目在 `rebar.config` 里声明插件后，`rebar3 compile` 直接编译 `.proto`。
2. **gRPC 协议**：按 grpc/grpc `doc/` 现行规范实现。以 grpcbox 作参考，并改掉它已知的缺口，见 [grpc-common.md](grpc-common.md) §9。
3. **传输**：服务端用 cowboy（HTTP/2），客户端用 gun（HTTP/2）。不用 chatterbox。
4. **伞库**：编译器、protobuf 运行时、gRPC 公共库、server、client、rebar3 插件各自是一个 app。

非目标（第一版）：xDS、ALTS、binary logging、grpc-web（列为后续，见 §7；binary logging 与 grpc-web 已在 M12 补上）、NIF 编解码。（text format 第一版只做了选项聚合值所需的子集，M12 补全，见 protobuf-runtime.md §6。）

## 2. 参考资料

都拉到 .13 的 `~/.cache/beamai_grpc-refs`，只读：

| 目录 | 来源 | 用途 |
|---|---|---|
| `protocolbuffers.github.io/content` | protobuf 官方文档 | 语言规范：proto2/proto3/edition-2023/edition-2024-spec、editions/features、encoding、json、field_presence、symbol_visibility |
| `protobuf/src/google/protobuf` | protobuf 主干（e5bed28，2026-11-25） | `descriptor.proto`（Edition 枚举已到 `EDITION_2026`）、WKT、`test_messages_*`、`unittest_*`、conformance |
| `protobuf/editions` | 同上 | 特性缺省值与 golden 测试 |
| `gpb` | 5.0.0（bb888b0） | 编译器结构参照，测试期对拍 |
| `grpc/doc` | grpc 主干（96687bc） | PROTOCOL-HTTP2、statuscodes、compression、keepalive、health-checking、server-reflection、wait-for-ready、service_config、connection-backoff、http-grpc-status-mapping |
| `grpc-proto` | grpc-proto（a0515b7） | health v1、reflection v1/v1alpha、testing（interop） |
| `grpcbox` | 8a8de03 | gRPC 层参照（Apache-2.0，可借鉴写法） |
| `chatterbox` | 仅作背景 | — |

缺的：`google/rpc/status.proto`、`google/rpc/error_details.proto`（在 googleapis 仓库），要在编码阶段补拉，见 tasks。

## 3. 伞库布局

```
beamai_grpc/
├── rebar.config               伞库配置，project_app_dirs = apps/*
├── apps/
│   ├── beamai_protobuf/       protobuf 运行时（生成代码只依赖它）
│   ├── beamai_protoc/         .proto 编译器（库 + escript）
│   ├── rebar3_beamai_grpc/    rebar3 插件（编 .proto、生成 gRPC 桩）
│   ├── beamai_grpc/           gRPC 公共库：状态码、metadata、分帧、压缩、超时、编解码器
│   ├── beamai_grpc_server/    cowboy 上的 gRPC 服务端 + health / reflection
│   └── beamai_grpc_client/    gun 上的 gRPC 客户端：channel、负载均衡、重试
├── designs/                   设计稿（本目录）
├── tasks/                     任务清单（tasks/README.md 是索引）
├── test/interop/              跨语言互通测试脚本（docker）
└── scripts/                   bootstrap、conformance 等脚本
```

依赖方向（只能自上而下）：

```
rebar3_beamai_grpc ──► beamai_protoc ──► beamai_protobuf
beamai_grpc_server ──► beamai_grpc ──► beamai_protobuf
beamai_grpc_client ──► beamai_grpc
beamai_grpc_server ──► cowboy (ranch, cowlib)
beamai_grpc_client ──► gun (cowlib)
```

- `beamai_protobuf` 不依赖任何第三方库。
- `beamai_protoc` 只依赖 `beamai_protobuf`。它要用到 descriptor.proto 的编解码，这部分代码是自举生成后提交进仓的，见 [protoc.md](protoc.md) §8。
- `beamai_grpc` 公共库只依赖 `beamai_protobuf`，外加可选的 `telemetry`。
- 第三方版本：cowboy 2.21.0、gun 2.8.0（cowlib 2.22.0、ranch 2.4.0 由它们带入）、telemetry 1.4.3，均为 2026-12 时 hex 上的最新版。
- 工具：rebar3 ≥ 3.25（cowboy 2.21 / gun 2.8 的 hex 元数据用 `>= x and < y` 写版本要求，3.24 解析不了）。.13 上要用 mise 的 rebar3 3.28，`/usr/local/bin/rebar3` 是 3.24。

## 4. 各 app 一句话职责

| app | 职责 | 设计稿 |
|---|---|---|
| beamai_protobuf | wire 原语（varint/zigzag/定长/长度前缀/group）、生成代码的辅助函数、未知字段、扩展注册表、类型注册表（全限定名 → 模块）、JSON 映射运行时、WKT（自举生成）、`Any` | [protobuf-runtime.md](protobuf-runtime.md) |
| beamai_protoc | 词法 → 语法 → AST → import 图 → 名字解析 → 自定义选项解释 → 特性解析 → 校验 → IR（FileDescriptorProto 形态的 map）→ Erlang 代码生成；命令行 `beamai_protoc` | [protoc.md](protoc.md) |
| rebar3_beamai_grpc | provider `protobuf compile`，挂在 `compile` 前；增量编译；同时生成 gRPC 服务 behaviour 与客户端桩 | [rebar3-plugin.md](rebar3-plugin.md) |
| beamai_grpc | 状态码、`grpc_error`、metadata 规则、grpc-timeout、grpc-message 百分号编码、Length-Prefixed-Message 分帧、压缩注册表、编解码器 behaviour（proto/json）、status details、拦截器类型、telemetry 事件名 | [grpc-common.md](grpc-common.md) |
| beamai_grpc_server | 自定义 `cowboy_stream` 处理器、服务注册表、四种调用方式、截止时间与取消、拦截器、优雅停机、health v1、reflection v1/v1alpha | [grpc-server.md](grpc-server.md) |
| beamai_grpc_client | channel（连接状态机）、subchannel（gun）、名字解析、pick_first / round_robin、连接退避、keepalive（A8）、wait-for-ready、service config（超时、消息大小、重试 A6）、带背压的流 API | [grpc-client.md](grpc-client.md) |

## 5. 全仓约定

- OTP 最低 28（`minimum_otp_vsn`），JSON 用 stdlib `json`。
- 编译选项沿用 beamai_extra：`warnings_as_errors` 只在 CI 档打开，平时为 warnings 全开。
- 检查：`rebar3 check` = xref + dialyzer + eunit + ct（同 beamai_extra 的 alias）。
- 二进制优先：字符串字段、metadata、路径一律用 binary；对外的原子只限编译期已知的名字（字段名、枚举符号、服务 / 方法名），**运行时从网络读到的字符串绝不转原子**。
- 每个 app 有自己的 `README.md`（中文）；公共 API 写 `-spec` 和 `-doc`（OTP 27+ 的文档属性）。
- 提交信息不带 `Co-Authored-By`。

## 6. 测试策略（总纲）

| 层 | 手段 |
|---|---|
| wire 原语 | eunit + PropEr（往返、边界值） |
| 语法 / 解析 | 解析 protobuf 主干里全部 `*.proto`（unittest_*、test_messages_*、descriptor.proto、WKT、editions golden）不报错 |
| IR | 与 protoc 产出的 `FileDescriptorSet` 逐字段对拍（protoc 用官方 release 二进制，放 `~/.cache/beamai_grpc-refs/bin`，测试档才用） |
| 编解码 | protobuf 官方 conformance 套件（binary + JSON），runner 在 docker 里构建；再与 gpb 对拍 proto2/proto3 的编码字节 |
| gRPC | ct：本仓 server ↔ 本仓 client；互通：grpc-go 的 interop client/server（docker，`grpc-proto/grpc/testing/test.proto`），覆盖 empty_unary、large_unary、client/server/ping_pong streaming、timeout、cancel、status_code_and_message、custom_metadata、unimplemented 等用例 |
| 线上协议 | h2spec 只当参考（cowboy 自己负责 HTTP/2 合规） |

## 7. 里程碑

| 里程碑 | 内容 | 任务文件 |
|---|---|---|
| M0 ☑ | 伞库骨架、CI 脚本、参考资料脚本化 | tasks/M0-skeleton.md |
| M1 | protobuf 运行时 wire 原语 | tasks/M1-runtime-wire.md |
| M2 | 编译器前端：词法、语法、AST（四种语法版本全覆盖） | tasks/M2-protoc-frontend.md |
| M3 | 编译器中端：import、名字解析、选项解释、特性解析、校验、IR；与 protoc 对拍 | tasks/M3-protoc-middle.md |
| M4 | 代码生成（maps）+ 自举 descriptor / WKT + 扩展 + 未知字段 | tasks/M4-protoc-codegen.md |
| M5 | JSON 映射 + conformance 全过 | tasks/M5-json-conformance.md |
| M6 | rebar3 插件 | tasks/M6-rebar3-plugin.md |
| M7 | gRPC 公共库 | tasks/M7-grpc-common.md |
| M8 | 服务端（cowboy） | tasks/M8-grpc-server.md |
| M9 | 客户端基础（gun、channel、四种调用） | tasks/M9-grpc-client.md |
| M10 | 客户端连接管理：解析、负载均衡、退避、keepalive、wait-for-ready、service config、重试 | tasks/M10-client-connectivity.md |
| M11 | health、reflection、status details、grpc-go 互通、基准 | tasks/M11-services-interop.md |
| M12（后续） | records / native records 消息格式、grpc-web、hedging、binary log | tasks/M12-later.md |

M1–M6（protobuf）和 M7 可以并行；M8/M9 依赖 M4（要能生成 health/reflection/testing 的代码）和 M7。
