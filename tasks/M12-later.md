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
- ☐ service config 从 DNS TXT 获取（A2）。
- ☐ binary logging、channelz、ORCA。
- ☑ protoc 插件模式（`protoc-gen-beamai`，读 CodeGeneratorRequest）：protoc 已解析并链接的
  `FileDescriptorProto` 直接作 IR 生成；支持模块名、oneof、JSON、未知字段与 gRPC 桩参数。
- ☐ text format 完整实现。
- ☐ 生成代码解码提速（目前是 gpb 的 0.5～0.7 倍，见 designs/bench-protobuf.md）：字段放进函数参数、最后一次构造 map；值的 varint 内联进函数头。
- ☐ 发布到 hex（beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc*）。

- ☐ 客户端精确发送背压：等 gun 暴露流的本地发送缓冲大小（designs/grpc-client.md §11）。
- ☐ 服务端 ping strike、主动 PING：要 cowboy 支持（designs/grpc-server.md §12）。
- ☐ 连接进程开销（designs/bench-grpc.md）：小消息 unary 时连接进程占约九成 reductions，看 cowlib 头校验与每 RPC 的 socket 写次数能否合并。
