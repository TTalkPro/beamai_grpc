# Changelog

[English](CHANGELOG.en.md) | 中文

## Unreleased

- 修复（第二轮审查）：发送背压等 gun 缓冲时照常处理到来的消息（hedging 不再卡住）；ORCA 报告值按 float 位模式存
  （极大值不再让调用 / subchannel 崩溃、极小值不丢），负 eps 按 0、非有限值忽略（不再让 channel 进程除零崩溃），
  换配置不再叠出多条权重重算定时器，等就绪的调用在第一张带权重的选择表上也能得到回复；channelz 列表 / 分页按 id 排序
  （原来可能漏项或重复）、socket 上的流按 END_STREAM 计成功 / 失败（A14）、channel 的 target 显示用户写的 target；
  binary logging 客户端在调用结束时补记已收到未交出的消息、本地结束（cancel / deadline / forget）只记 CANCEL、
  服务端 authority 带端口。
- 客户端精确发送背压：gun 的 `stream_info` 给出 `local_buffer_size`（TTalkPro/gun 补丁）时，排队超过 `send_buffer`
  就让 `send` 等，流结束 / 断开 / deadline 时不再等；没有这个键的 gun 照旧只做邮箱同步。
- 依赖：gun 改用 fork https://github.com/TTalkPro/gun 的 tag `2.8.0-patch`（HTTP/2 选项 `notify_goaway`、
  `stream_info` 的 `local_buffer_size`），cowlib 改用 master 分支（这个 gun 需要）；空闲连接上的 too_many_pings 现在也能发现。
  git 依赖解决之前不能发 hex。
- ORCA（gRFC A51）：服务端选项 `orca => #{recorder, per_call, oob, min_report_interval}`，按服务端 / 按调用记录负载
  （`bgs_orca`），每个调用的报告放进 trailer `endpoint-load-metrics-bin`，OOB 服务 `xds.service.orca.v3.OpenRcaService`；
  客户端 `bgc_orca:load_report/1`。
- 负载均衡策略 `weighted_round_robin`（gRFC A58）：按后端报告的负载算权重，per-call 或 OOB 两种报告方式；
  `bgc_lb` 新增可选回调 `orca/1`、`weights/2`、`update_period/1`。
- channelz（gRFC A14）：服务端选项 `channelz => true` 注册 `grpc.channelz.v1.Channelz`；服务端、监听、
  server 连接、channel、subchannel、client 连接的状态 / 计数 / trace 总是收集（`bg_channelz`）。
  `beamai_grpc` 应用现在有自己的监督树（登记进程），使用前要启动应用（依赖它的两个应用会自动启动）。
- binary logging（gRFC A16）：server 与 channel 选项 `binary_log => #{filter => Filter, sink => Sink}`；
  过滤语法同 `GRPC_BINARY_LOG_FILTER`；sink 是函数、`{Module, Arg}` 或自带的文件 sink `bg_binlog_file`
  （长度前缀格式，与 grpc-go 相同）。客户端在调用层记录。见 designs/binlog.md。
- protobuf 文本格式：生成模块导出 `to_text/2,3`、`from_text/2,3`（运行时 `bpb_text`，门面
  `beamai_protobuf:to_text/from_text`）；group / DELIMITED、扩展、Any 展开、保留字段名、未知字段输出
  （`print_unknown`）；conformance 的 text format 套件 909 个全过。生成模块需要重新生成。
- 生成代码解码提速：由 gpb 的 0.5～0.7 倍提到 0.8～0.9 倍（Tree 超过 gpb）（累加器预置零值、短值在函数头匹配、varint 展开、
  小函数内联）。生成模块需要重新生成（解码结果不变）。
- 客户端：DNS TXT 里的 service config（gRFC A2），channel 选项 `dns_service_config`（缺省关）；dns target 支持
  authority（`dns://10.0.0.53/host:port`，直接问指定的 DNS 服务器）；解析器 behaviour 可返回 service config。
- 修复（审查）：grpc-web text 模式丢尾 / 消息延后一帧、拒绝响应缺 CORS 头、不合法 base64 崩溃；
  `max_connection_age_grace => infinity` 实际约 31 s、连接年龄进程在监听重启后失效；hedging 流式调用挂住、
  退避中 deadline 到期崩溃（retryPolicy 也受影响）、`nonFatalStatusCodes: []` 被拒、不理 pushback；
  records 模式枚举字段崩溃、map 字段缺省值、丢未知字段与扩展；maps 模式生成代码的 spec 被放宽（bootstrap 检查失败）。
- 服务端选项写错（`max_connection_age` 等）时 `start/2` 返回 `{error, {bad_option, K, V}}`，`child_spec/2` 抛同样的错误。
- 客户端 hedging（gRFC A6）：service config 支持 `hedgingPolicy`（`maxAttempts` 含第一次、2～5；
  `hedgingDelay` 缺省 0；`nonFatalStatusCodes` 缺省空表；与 `retryPolicy` 互斥）。第一次请求立即发出，
  之后每隔 `hedgingDelay` 并行发一条新尝试；任一尝试收到响应头即提交（取消其余 hedge、清空重放缓冲）；
  Trailers-Only 的失败在 `nonFatalStatusCodes` 里只结束该尝试，其它 hedge 继续，否则取消其余并返回错误；
  `retryThrottling` 的令牌不足时不再发新 hedge。
- 服务端 grpc-web 支持（PROTOCOL-WEB.md）：选项 `grpc_web => true | #{cors => Origin}` 打开 HTTP/1.1 监听；
  支持 `application/grpc-web[+proto|+json]` 与 `application/grpc-web-text[+proto|+json]`，trailers 放在响应体
  最后一帧，text 模式做增量 base64；CORS 普通 RPC 头与 `OPTIONS` 预检已实现。
- 生成器消息表示选项 `msg_format`（`maps` 缺省 / `records` / `native_records`）：`records` 在
  encode / decode / merge / verify / JSON 公共 API 边界转换 record，内部仍用 map；`native_records`
  在 `.erl` 里生成 Erlang 实验语法的 native record 并导出，`.hrl` 用 `-import_record` 引用。命令行
  `--msg_format`、protoc 插件 `msg_format` 和 rebar3 插件 `msg_format` 都已接入。`native_records` 是实验功能
  （OTP 28 编译不了，未在实现 EEP 79 的 OTP 上验证）。
- protoc 插件 `protoc-gen-beamai`：读取 `CodeGeneratorRequest`，按与直接编译一致的规则生成消息代码和
  gRPC 桩；支持模块名、oneof、JSON、未知字段与 `grpc=server|client|both`（或 `grpc=server,client`）参数；
  响应声明 proto3 `optional` 与 editions（`EDITION_PROTO2` ～ `EDITION_2026`）。插件模式要显式进入：以
  `protoc-gen-beamai` 的名字运行（`rebar3 escriptize` 建软链）或设 `BEAMAI_PROTOC_PLUGIN=1`
  （`scripts/check-plugin.sh`）。
- 服务端选项 `reflection` 可以给 `#{deps => all | none}`：`none` 时 reflection 只回请求的文件、不带传递依赖
  （缺省 `all`，与 grpc-go 一致）。
- 服务端连接年龄上限：`max_connection_age`（毫秒）与 `max_connection_age_grace`（`MAX_CONNECTION_AGE` / `MAX_CONNECTION_AGE_GRACE`）。每个 server 一个进程定期扫描连接，到期（±10% 抖动）用 `sys:terminate/3` 让 cowboy 走优雅 GOAWAY，宽限期到了还没结束就杀掉；已开着的流照常跑完（`bgs_conn_age`）。
- 服务端选项：`max_recv_window`（每流接收窗口，缺省 1 MiB）、`max_pending`（已转发未取上限，缺省 1 MiB）；`max_recv_message_size` / `max_send_message_size` 可以给一张表，按方法（`:path`）或服务名覆盖上限。
- 性能：常见 content-type（`application/grpc`、`application/grpc+proto`、`application/grpc+json`）与 subtype（`proto` / `json`）走快速路径，不再每个 RPC 都 `string:lowercase`；`grpc-accept-encoding` 的值缓存在 persistent_term；服务端的固定响应头每个流只算一次；收请求头时先判保留键再判键是否合法。
- 内置服务（M11）：`grpc.health.v1.Health`（Check / List / Watch，`beamai_grpc_health:set_status/3`，停机时先置 NOT_SERVING）与 `grpc.reflection.v1` / `v1alpha` 的 `ServerReflection`；服务端选项 `health` / `reflection`，缺省关。grpcurl 验收脚本 `scripts/check-grpcurl.sh`。
- 互通（M11）：`test/interop/`（TestService 的服务端与客户端），`test/interop/run.sh self | go-client | go-server` 与 grpc-go v1.72.0 双向通过。
- 基准（M11）：`test/bench/run.sh`（ghz，对比 grpcbox，连接进程 / handler 的 reductions 占比），结果见 `designs/bench-grpc.md`。
- 示例 `examples/route_guide`（四种调用）；从 grpcbox 迁移的说明 `docs/grpcbox-migration.md`。
- 服务端 HTTP/2 防洪缺省值放宽（每秒 100000 帧、200 次 RST_STREAM、1000 次取消）：cowboy 的缺省值在每秒几千次 unary 时回 GOAWAY ENHANCE_YOUR_CALM。
- 修复：服务的请求 / 响应类型是 import 进来的消息时编解码报 `unknown_message`（`bg_codec:pb_for/2`）。
- `bg_frame` 选项 `flags`：拆帧带出压缩标志；服务端 `bgs_ctx:request_compressed/1`、`bgs_stream_ref:last_compressed/1`。
- 客户端：gun 支持 `notify_goaway` 时自动用它发现 too_many_pings（含空闲连接）；不支持的 gun 按被取消的流推断（补丁 `patches/gun-2.8.0-notify-goaway.patch`）。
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
