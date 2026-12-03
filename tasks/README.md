# 任务索引

设计稿在 `designs/`，总览见 [designs/00-overview.md](../designs/00-overview.md)。
状态：☐ 未开始　◐ 进行中　☑ 完成。每个任务完成时在对应文件里打勾并写明验收结果。

| 里程碑 | 文件 | 依赖 | 状态 |
|---|---|---|---|
| M0 伞库骨架 | [M0-skeleton.md](M0-skeleton.md) | — | ☑ |
| M1 protobuf 运行时 wire 原语 | [M1-runtime-wire.md](M1-runtime-wire.md) | M0 | ☑ |
| M2 编译器前端 | [M2-protoc-frontend.md](M2-protoc-frontend.md) | M0 | ☑ |
| M3 编译器中端 + IR 对拍 | [M3-protoc-middle.md](M3-protoc-middle.md) | M2 | ☐☑ |
| M4 代码生成 + 自举 | [M4-protoc-codegen.md](M4-protoc-codegen.md) | M1、M3 | ☐ |
| M5 JSON + conformance | [M5-json-conformance.md](M5-json-conformance.md) | M4 | ☐ |
| M6 rebar3 插件 | [M6-rebar3-plugin.md](M6-rebar3-plugin.md) | M4 | ☐ |
| M7 gRPC 公共库 | [M7-grpc-common.md](M7-grpc-common.md) | M0（status details 部分要 M4） | ☐ |
| M8 服务端 | [M8-grpc-server.md](M8-grpc-server.md) | M6、M7 | ☐ |
| M9 客户端基础 | [M9-grpc-client.md](M9-grpc-client.md) | M6、M7 | ☐ |
| M10 客户端连接管理 | [M10-client-connectivity.md](M10-client-connectivity.md) | M9 | ☐ |
| M11 内置服务 + 互通 + 基准 | [M11-services-interop.md](M11-services-interop.md) | M8、M9 | ☐ |
| M12 后续 | [M12-later.md](M12-later.md) | — | ☐ |

可并行：M1 ∥ M2 → M3；M7 可以和 M2–M6 并行。
