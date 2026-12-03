# M12 后续（不排期）

- ☐ records / native records 消息格式（`{msg_format, records | native_records}`）。
- ☐ grpc-web（PROTOCOL-WEB.md），以 cowboy 中间层的形式实现。
- ☐ hedging（A6 的另一半）、service config 从 DNS TXT 获取（A2）。
- ☐ binary logging、channelz、ORCA。
- ☐ protoc 插件模式（`protoc-gen-beamai`，读 CodeGeneratorRequest）。
- ☐ text format 完整实现。
- ☐ 生成代码解码提速（目前是 gpb 的 0.5～0.7 倍，见 designs/bench-protobuf.md）：字段放进函数参数、最后一次构造 map；值的 varint 内联进函数头。
- ☐ 发布到 hex（beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc*）。

- ☐ 服务端 `MAX_CONNECTION_AGE` / `MAX_CONNECTION_AGE_GRACE`：`ranch:procs` 定期扫描 + `sys:terminate` 走 cowboy 的优雅 GOAWAY（评估见 designs/grpc-server.md §12）。
- ☐ 客户端精确发送背压：等 gun 暴露流的本地发送缓冲大小（designs/grpc-client.md §11）。
- ☐ 服务端 ping strike、主动 PING：要 cowboy 支持（designs/grpc-server.md §12）。
- ☐ 连接进程开销（designs/bench-grpc.md）：小消息 unary 时连接进程占约九成 reductions，看 cowlib 头校验与每 RPC 的 socket 写次数能否合并。
