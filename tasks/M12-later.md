# M12 后续（不排期）

- ☐ records / native records 消息格式（`{msg_format, records | native_records}`）。
- ☐ grpc-web（PROTOCOL-WEB.md），以 cowboy 中间层的形式实现。
- ☐ hedging（A6 的另一半）、service config 从 DNS TXT 获取（A2）。
- ☐ binary logging、channelz、ORCA。
- ☐ protoc 插件模式（`protoc-gen-beamai`，读 CodeGeneratorRequest）。
- ☐ text format 完整实现。
- ☐ 生成代码解码提速（目前是 gpb 的 0.5～0.7 倍，见 designs/bench-protobuf.md）：字段放进函数参数、最后一次构造 map；值的 varint 内联进函数头。
- ☐ 发布到 hex（beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc*）。
