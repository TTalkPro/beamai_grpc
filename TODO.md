# TODO

M0～M11 已完成（M11 = c75dfe4）；M12 的部分条目也已完成（见 tasks/M12-later.md 的 ☑）。
下面是全部未完成项，均不排期；来源见每条后面的链接。
任务的正式记录仍在 [tasks/M12-later.md](tasks/M12-later.md)，两边一起改。

## 等上游

- [x] **客户端 GOAWAY 通知**：依赖改用 fork TTalkPro/gun 的 tag `2.8.0-patch`（加了 `notify_goaway`）+ cowlib master，
  客户端按运行时探测自动启用，`bgc_conn_SUITE:too_many_pings_idle` 不再跳过。发布前要定：等上游发版，或 hex 发布前
  换掉 git 依赖（hex 包不能依赖 git）。上游 PR 由仓主提。（[grpc-client.md §10](designs/grpc-client.md)）
- [x] **客户端精确发送背压**：gun 补丁（`stream_info` 返回 `local_buffer_size`，`patches/gun-stream-info-local-buffer-size.patch`）
  已进 fork 的 tag `2.8.0-patch`（8f8ed13，lock 已更新），`bgc_call` 按它等待，`send_backpressure*` 不再跳过。
  （[grpc-client.md §11](designs/grpc-client.md)）
- [x] ~~**服务端 ping strike 与主动 PING**~~ **不做（仓主定，2026-12-04）**：cowboy 在连接进程里直接回 PING ACK、
  没有回调，也不能主动发 PING，做它要 fork cowboy；这项只是保护性的（防 PING 洪水、早发现死连接），不影响协议
  正确性与互通，不值得 fork。现状够用：`max_received_frame_rate` 粗略限制，死连接靠 `idle_timeout` 与 TCP
  keepalive 兜底。（[grpc-server.md §12](designs/grpc-server.md)）

## 服务端

- [x] **MAX_CONNECTION_AGE / MAX_CONNECTION_AGE_GRACE**：每个 server 一个进程定期 `ranch:procs` 扫描，到期
  （±10% 抖动）`sys:terminate` 走 cowboy 的优雅 GOAWAY，宽限期到了 `exit(Pid, kill)`。已实测可行，工作量小。
  （[grpc-server.md §12](designs/grpc-server.md)）→ 已实现：服务端选项 `max_connection_age` /
  `max_connection_age_grace`，模块 `bgs_conn_age`，验收见 `bgs_SUITE` 的 `max_connection_age` 三例。
- [x] 接收窗口（1 MiB）与已转发未取上限（1 MiB）做成选项；消息大小上限支持按方法覆盖。
  （[grpc-server.md §11](designs/grpc-server.md)）→ 已实现：选项 `max_recv_window` / `max_pending`；
  `max_recv_message_size` / `max_send_message_size` 给表时按方法（`:path`）或服务名覆盖。
- [x] reflection 返回整条依赖链还是只返回请求的文件，做成可配置（目前与 grpc-go 一致：同一流上发过的依赖不再发）。
  （[grpc-server.md §12](designs/grpc-server.md)）→ 已实现：服务端选项 `reflection => #{deps => all | none}`，
  `none` 时只回请求的文件；缺省 `all`（与 grpc-go 一致）。

## 性能

- [x] **连接进程开销**（本仓能做的已做，其余不做）：单连接小消息 unary 落后 grpcbox 约 10%（最初测得约 1/3），连接进程占约九成 reductions。
  （[bench-grpc.md](designs/bench-grpc.md)）
  - [x] 本仓可改（约 3%）：固定响应头预先编码、metadata 校验与 cowlib 去重；`bg_codec:lookup/1`、
    `parse_content_type` 对常见 content-type 走快速路径（省掉 `string:lowercase`）。
    → 已做：常见 content-type / subtype 的快速路径、`grpc-accept-encoding` 缓存在 persistent_term、
    服务端固定响应头每个流只算一次、收请求头时先判保留键再判键是否合法。
    已重测（designs/bench-grpc.md 第三次运行）：单连接空消息 unary 落后 grpcbox 9%（之前 13%），收益在噪声范围内。
  - [x] ~~要改上游：每个 RPC 4 次 socket 写的合并（cowboy）、hpack 动态表用列表查找、每次发送遍历全部流算连接缓冲（cowlib）。~~
    **不做（仓主定，2026-12-04）**：要 fork cowboy / cowlib，而差距（9%）已在噪声范围内，不值得。
- [x] 基准补一组 grpcbox 调大 `initial_window_size` 后的 256 KiB 数据（现在它的 interop 配置固定 64 KiB，对它不完全公平）。
  → 已做：`test/bench/run.sh` 加了 `grpcbox_bigwin` 对照（窗口 1 MiB），实测 **rps 没变**（575 → 537），
  说明 256 KiB 的差距不是流控窗口造成的；designs/bench-grpc.md 的观察 2 已改。
- [x] **生成代码解码提速**：由 gpb 的 0.5～0.7 倍提到 0.8～0.9 倍（Tree 超过 gpb）；做法见 designs/bench-protobuf.md。
  剩下的差距主要是 string 的 UTF-8 校验（gpb 缺省不校验）。字段放进函数参数没做（改动大、收益已不明显）。
  （[bench-protobuf.md](designs/bench-protobuf.md)）

## 客户端

- [x] hedging（gRFC A6 的另一半）。
  → 已实现：`hedgingPolicy`（`maxAttempts` / `hedgingDelay` / `nonFatalStatusCodes`，与 retryPolicy 互斥）；
  并行尝试、任一尝试收到响应头即提交并取消其余、非致命失败只结束该尝试、令牌不足时不再发新 hedge。
- [x] service config 从 DNS TXT 获取（gRFC A2）。（[grpc-client.md](designs/grpc-client.md)）
  → 已实现：channel 选项 `dns_service_config`（缺省关），dns target 支持 authority；见 grpc-client.md §12。

## protobuf / 编译器

- [x] records / native records 消息格式（`{msg_format, records | native_records}`）。
  → 已实现：公共 API 边界做 map ↔ record 转换，内部编码 / 解码 / 合并 / 校验 / JSON 继续用 map；
  `native_records` 生成 Erlang 实验语法。
- [x] protoc 插件模式（`protoc-gen-beamai`，读 CodeGeneratorRequest）。（[protoc.md](designs/protoc.md)）
- [x] text format 完整实现：`to_text` / `from_text`（`bpb_text`），conformance 的 text format 套件 909 个全过；
  见 designs/protobuf-runtime.md §6。

## 新功能（第一版的非目标）

- [x] grpc-web（PROTOCOL-WEB.md），以 cowboy 中间层的形式实现。
  → 已实现：服务端选项 `grpc_web => true | #{cors => Origin}`，同一监听打开 HTTP/1.1；支持 binary / text
  与 proto / JSON content-type、响应体 trailers 帧、CORS 与预检。
- [x] binary logging（gRFC A16）：server / channel 选项 `binary_log`，见 designs/binlog.md。
- [x] channelz（gRFC A14）：服务端选项 `channelz => true`，见 designs/channelz.md。
- [x] ORCA（gRFC A51）与 weighted_round_robin（A58）：见 designs/orca.md。
- [ ] xDS、ALTS（[00-overview.md](designs/00-overview.md) 列为非目标，暂无计划）。

## 发布

- [ ] 发布到 hex：beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc、beamai_grpc_server、beamai_grpc_client。
- [ ] 推送：本地 main 领先 origin 若干提交，未推送。

## 审查修复（2026-12-04，已提交 b99ed20）

M12 已完成条目审查出的约 30 个问题已修复（grpc-web、连接年龄、hedging、records、protoc 插件、bootstrap 检查），
清单见 [tasks/M12-later.md](tasks/M12-later.md) 末节。注意一处用法变化：protoc 插件要用
`_build/default/bin/protoc-gen-beamai`（或设 `BEAMAI_PROTOC_PLUGIN=1`），直接把 `beamai_protoc` 当插件不再可行。
