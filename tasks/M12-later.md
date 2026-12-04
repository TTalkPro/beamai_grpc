# M12 后续（不排期）

已完成的条目（2026-12-03）：

- ☑ 服务端 `MAX_CONNECTION_AGE` / `MAX_CONNECTION_AGE_GRACE`：选项 `max_connection_age` /
  `max_connection_age_grace`，模块 `bgs_conn_age`（每个 server 一个进程，定期 `ranch:procs` 扫描，
  到期 `sys:terminate` 走 cowboy 的优雅 GOAWAY，宽限期到了 `exit(Pid, kill)`）。
- ☑ 服务端接收窗口 / 已转发未取上限做成选项（`max_recv_window` / `max_pending`）；
  消息大小上限支持按方法（`:path`）或服务名覆盖。
- ☑ 连接进程开销里本仓能改的那部分：常见 content-type / subtype 快速路径、`grpc-accept-encoding`
  缓存、固定响应头每个流只算一次、metadata 保留键先判。
- ☑ reflection 的依赖返回方式可配：服务端选项 `reflection => #{deps => all | none}`（`none` 只回请求的文件），
  缺省 `all`（与 grpc-go 一致）。

- ☑ records / native records 消息格式（`{msg_format, records | native_records}`）：公共 API 在
  `'$to_map'/2` / `'$from_map'/2` 边界转换，内部递归 / JSON / 扩展继续用 map；`native_records`
  输出 Erlang 实验语法（`-record #Name{}`、`-export_record` / `-import_record`）。
- ☑ grpc-web（PROTOCOL-WEB.md），以 cowboy 中间层的形式实现：选项 `grpc_web => true | #{cors => Origin}`；
  HTTP/1.1 与 h2 共用监听，binary / text、proto / JSON、响应体 trailers 帧、CORS 预检都已支持。
- ☑ hedging（A6 的另一半）：`hedgingPolicy`（`maxAttempts` / `hedgingDelay` / `nonFatalStatusCodes`，
  与 retryPolicy 互斥）；并行发多次尝试，任一拿到响应头即提交并取消其余；非致命失败只结束该尝试；
  `retryThrottling` 的令牌不足时不再发新 hedge。
- ☑ service config 从 DNS TXT 获取（A2）：channel 选项 `dns_service_config`（缺省关），每次解析另查
  `_grpc_config.<host>`，按 choice 选出配置；dns target 支持 authority（指定 DNS 服务器）。见
  designs/grpc-client.md §12。
- ☑ binary logging（gRFC A16）：server / channel 选项 `binary_log => #{filter, sink}`，A16 过滤语法（`{h:N;m:M}`、
  排除）、`GrpcLogEntry` 七种事件、h / m 截断、文件 sink `bg_binlog_file`（与 grpc-go 同格式）；见 designs/binlog.md。
  测试：`bg_binlog_tests`（35 例）、`bgc_SUITE` 的 binlog 组（5 例，服务端与客户端两边对照）。
- ☑ channelz（gRFC A14）：服务端选项 `channelz => true` 注册 `grpc.channelz.v1.Channelz`（七个 RPC），数据总是收集
  （登记表 `bg_channelz`，`beamai_grpc` 应用新增监督树）；见 designs/channelz.md。测试：`bg_channelz_tests` 6 例、
  `bgc_SUITE` 的 channelz 组 2 例。
- ☑ ORCA（gRFC A51）与 weighted_round_robin（A58）：服务端选项 `orca`（每个调用的 trailer 报告、OOB 服务
  `OpenRcaService`，`bgs_orca` 两种记录方式）；客户端 `bgc_orca:load_report/1`、per-call / OOB 记录到 subchannel，
  策略 `weighted_round_robin`（按权重的 EDF 调度表）；见 designs/orca.md。测试：`bgc_orca_tests` 6 例、
  `bgs_orca_tests` 2 例、`bgc_SUITE` 的 orca 组 5 例（10:1 负载实测分配 500:50）。
- ☑ protoc 插件模式（`protoc-gen-beamai`，读 CodeGeneratorRequest）：protoc 已解析并链接的
  `FileDescriptorProto` 直接作 IR 生成；支持模块名、oneof、JSON、未知字段与 gRPC 桩参数。
- ☑ text format 完整实现：运行时 `bpb_text`，生成模块导出 `to_text/2,3`、`from_text/2,3`（与 JSON 共用 `'$json'/1`，
  group 式字段带 `text`、保留字段名 `reserved`）；门面 `beamai_protobuf:to_text/from_text`；conformance text format
  909/909，`bpc_gpb_SUITE` 加文本往返性质，`bpc_text_SUITE` 8 例。
- ☑ 生成代码解码提速：累加器预置零值 + `:=` 更新、短值在函数头匹配（varint / 定长 / 浮点 / 长度前缀、map entry）、
  `'$dv'` 展开到 10 字节、小函数内联；由 gpb 的 0.5～0.7 倍提到 0.8～0.9 倍（Tree 超过 gpb）（designs/bench-protobuf.md）。
  `bpc_gpb_SUITE` 的生成器偏向 varint / 长度前缀的字节数边界。
- ☐ 发布到 hex（beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc*）。

- ☐ 客户端精确发送背压：等 gun 暴露流的本地发送缓冲大小（designs/grpc-client.md §11）。
- ☐ 服务端 ping strike、主动 PING：要 cowboy 支持（designs/grpc-server.md §12）。
- ☐ 连接进程开销（designs/bench-grpc.md）：小消息 unary 时连接进程占约九成 reductions，看 cowlib 头校验与每 RPC 的 socket 写次数能否合并。

## 2026-12-04 审查修复

对 M12 已完成的条目做了一轮代码审查，修复：

- grpc-web：text 模式 Trailers-Only 丢尾、流式消息尾巴拖到下一帧（改为逐帧编码）、init 拒绝缺 CORS 头、
  不合法 base64 崩溃；预检回显请求头；浏览器传输层头不进 metadata。
- 连接年龄：`max_connection_age_grace => infinity` 被 `goaway_complete_timeout` 截成约 31 s；扫描进程在监听重启时
  退出 / 换选项后残留；坏选项启动时就报错。reflection `deps` 不再存 persistent_term。
- hedging：流式 hedging 在 recv 超时 / headers/2 后挂住；退避期间 deadline 到期崩溃（也影响 retryPolicy）；
  `nonFatalStatusCodes: []` 被判不合法；hedging 不理 pushback；挑不到连接时不再排下一个 hedge；
  透明重试失败结束整个调用；hedge 的 pick 可能阻塞；hedge 之间 send 返回 closed；缓存溢出不取消其余 hedge。
- records：proto3 枚举字段生成崩溃；map 字段缺省 `[]`；编码 / 合并 / 校验丢未知字段与扩展；
  `verify_msg` 抛异常；生成代码有告警；Any 的 JSON；bootstrapped 模块名；native_records 输出顺序与分词。
- protoc 插件：没声明 `supported_features`（protoc 拒绝 proto3 optional 与 editions）；`grpc=server,client`；
  插件模式改为显式进入（`protoc-gen-beamai` 名字 / `BEAMAI_PROTOC_PLUGIN=1`），不再按 stdin 猜。
- 生成器在 maps 模式下也把 spec 放宽成 `term()`、hrl 多一个空行（bootstrap 检查失败），已恢复为与之前逐字节相同。
