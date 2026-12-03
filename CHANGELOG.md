# Changelog

## Unreleased

- 伞库骨架：beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc、beamai_grpc_server、beamai_grpc_client。
- `scripts/fetch-refs.sh`：按固定 commit 拉取参考资料、google/rpc proto、protoc。
- beamai_protobuf：wire 原语 `bpb_wire`、UTF-8 校验 `bpb_utf8`、未知字段工具 `bpb_unknown`（M1）。
- beamai_protoc：词法 `bpc_scan`、语法 `bpc_parse`（proto2 / proto3 / Edition 2023 / 2024，错误恢复）、聚合值 `bpc_textfmt`、诊断 `bpc_diag`（M2）。
- beamai_protoc 中端（M3）：`bpc_front` 总控（按依赖顺序逐文件处理，与 protoc 相同）、`bpc_imports`、`bpc_symbols`（C++ 作用域查找）、`bpc_ir`（FileDescriptorProto 形态的 IR）、`bpc_options`（内置 / 自定义选项、聚合值、Any、MessageSet）、`bpc_features`（缺省值从 descriptor.proto 现场算、legacy 换算、继承、生命周期校验）、`bpc_locs`（诊断位置表）；未使用 import 警告。语料 210 个文件的 descriptor 与 protoc 36.2 逐字节相同。
- beamai_protoc 中端补齐 build / cross-link / 校验三段：`bpc_build`、`bpc_link`、`bpc_validate`（ValidateOptions、map 冲突、命名风格、规模上限、STRICT 可见性），`bpc_front` 改为照 protoc BuildFile 深度优先；239 个负面用例的诊断与 protoc 36.2 逐行一致。
- Edition 2026 改为缺省支持（protoc 36.2 已正式支持）；UNSTABLE 仍走 `experimental_editions`，并按 protoc 换用定长整数类型表（`int32` → sfixed32、`varint32` 等新名字）。
- AST 补上 protoc 报错用到的位置：`type_pos`、`number_pos`、选项的 `name_pos` / `value_pos`、范围的 `range_pos`、`extendee_pos`、rpc 类型位置；rpc 节点加 `body`。
- 诊断输出改成与 protoc 完全相同：错误不带 `error:` 前缀，按产生顺序输出。
- beamai_protoc 代码生成（M4）：maps 表示的编码 / 解码 / 合并 / 校验 / 内省（`bpc_gen_*`），对外 API `beamai_protoc:compile_file/2` 等；descriptor 与 WKT 自举进 beamai_protobuf（`scripts/bootstrap.sh [--check]`）；与 gpb 随机对拍一致；基准见 `designs/bench-protobuf.md`。
- beamai_protobuf 运行时：`bpb_registry`（惰性扫描 + 显式注册）、`bpb_ext`（扩展惰性解码）、`bpb_descriptor`、门面 `beamai_protobuf`。
- JSON 映射（M5）：生成模块的 `to_json` / `from_json`（字段元数据 `'$json'/1`）+ 运行时 `bpb_json`（选项 emit_defaults / use_proto_names / enum_as_int / ignore_unknown、WKT 特殊格式、Any、扩展）；`bpb_wkt` 帮助函数；门面 `beamai_protobuf:to_json/2,3`、`from_json/2,3`。
- conformance：`scripts/conformance.sh build | run`（runner 36.2 在 docker 里构建），binary + JSON 5648 个全过（含 Recommended），失败清单 `test/conformance/failure_list.txt` 只有 1 条有理由的 Recommended。
- 二进制解码：tag 超过 5 字节或字段号超过 2^29-1 时报错。
- gRPC 客户端连接管理（M10）：名字解析（`dns:///`、`ipv4:`、`ipv6:`、`unix:`、`unix-abstract:`，可登记自定义 scheme，重新解析与定期刷新）；负载均衡 behaviour `bgc_lb`（pick_first 按 A62、round_robin）；keepalive（A8）；GOAWAY 处理与透明重试；channel 空闲超时；service config（loadBalancingConfig、methodConfig、retryPolicy、retryThrottling）；A6 重试（含 pushback、提交、重试缓存、`grpc-previous-rpc-attempts`）。
- gRPC 客户端基础（M9）：channel（静态地址、pick_first、连接状态机与退避、`persistent_term` 选择器、等待队列、wait-for-ready）；`bgc` 调用 API（unary 与流、接收背压、近似的发送背压、deadline、取消、压缩、消息大小上限、拦截器与消息钩子、telemetry）；TLS。
- 生成的 server streaming 客户端桩在发送失败时返回错误（原来会崩溃）。
- gRPC 服务端（M8）：cowboy 上的自定义 `cowboy_stream` 处理器；四种调用、拉模式流句柄、接收 / 发送背压、deadline、取消、错误与 details、压缩协商、消息与请求头大小上限、拦截器（含流消息钩子）、auth、telemetry、优雅停机、TLS（ALPN h2）、`child_spec/2`。
- gRPC 公共库（M7）：状态码与 HTTP / RST_STREAM 映射、metadata（`-bin` base64、保留键、大小）、`grpc-timeout`、`grpc-message` 百分号编码、增量拆帧（读到头部即检查上限）、压缩注册表（identity / gzip / deflate + 自定义，流式解压限制产出）与协商、proto / json 编解码器、请求头 / 响应头 / trailers / Trailers-Only、`google.rpc.Status` 详情（含 error_details 快捷构造与 code 一致性校验）、telemetry 事件。
- 生成器：只有枚举、没有消息的文件带 `nowarn_function`，dialyzer 不再告警。
- rebar3 插件（M6）：`rebar3 protobuf compile | clean | descriptor`，增量（清单 + 内容哈希）、依赖的 `priv/proto` 进 include 路径；gRPC 桩 `<pkg>_<svc>_bhvr` / `<pkg>_<svc>_client`（编译器选项 `grpc`）；示例 `examples/helloworld` 与验收脚本 `scripts/check-examples.sh`。
- 命令行 `beamai_protoc`（escript，`rebar3 escriptize`），参数风格同 protoc。
- `beamai_protoc` 选项 `code => false`（只写 descriptor）；输出带传递 import 列表 `imports`。
- `beamai_protobuf/priv/proto`：内置 protoc 36.2 发行包的 .proto（BSD-3）与 googleapis `google/rpc`（Apache-2.0），附各自许可证。
