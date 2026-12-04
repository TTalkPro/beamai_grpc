# binary logging（gRFC A16）

把 RPC 的事件按 `grpc.binarylog.v1.GrpcLogEntry` 记下来，供离线排查、回放。服务端与客户端都支持，缺省关闭。

## 1. 配置

server 选项与 channel 选项同名：

```erlang
binary_log => #{filter => "Foo/*,Bar/Baz{h:256;m:1024},-Foo/Secret", sink => Sink}
```

- `filter`：A16 的过滤语法（与 `GRPC_BINARY_LOG_FILTER` 相同，可以直接传 `os:getenv("GRPC_BINARY_LOG_FILTER")`）。
  逗号分隔的条目，每条是 `*`、`服务/*` 或 `服务/方法`，后面可选 `{h}` / `{h:N}` / `{m}` / `{m:N}` / `{h:N;m:M}`；
  没有花括号等于 header 与 message 都完整记录。`-服务/方法` 表示排除（不能带选项）。
  匹配优先级：方法 > 服务 > `*`。`*` 只能出现一次，同一方法 / 服务重复、`-*`、`-服务/*`、带选项的排除都是配置错误。
  `{h}` / `{m}` 只记 header / 只记 message（另一种记 0 字节）。
- `sink`：
  - `fun((binary()) -> any())`：每条编码好的 `GrpcLogEntry` 调一次（在连接进程 / 调用方进程里同步调用，要快）；
  - `{Module, Arg}`：调 `Module:write(Arg, Entry)`；
  - 自带 `bg_binlog_file`：`bg_binlog_file:child_spec(Name, Path)` 放进用户的监督树，sink 写 `{bg_binlog_file, Name}`。
    文件格式与 grpc-go 的 `NewTempFileSink` 相同：每条前面 4 字节大端长度。写入是异步的（cast）。
- 配置在 `start/2` / `start_channel/3` 时解析，写错返回 `{error, {bad_option, binary_log, ...}}`。

## 2. 记录什么

每个调用一个 `call_id`（节点内唯一，`erlang:unique_integer([positive, monotonic])`），条目的
`sequence_id_within_call` 从 1 开始。`logger` 是 `LOGGER_SERVER` / `LOGGER_CLIENT`。

| 事件 | 服务端 | 客户端 |
|---|---|---|
| CLIENT_HEADER | 请求头校验通过、开始调用时；带 `peer` | 开调用时（选好连接之后，`authority` 取连接的 host:port） |
| CLIENT_MESSAGE | 每条请求消息（解压后的序列化字节） | 每条发出的消息（编码后、压缩前） |
| CLIENT_HALF_CLOSE | 请求方向结束 | `close_send` |
| SERVER_HEADER | 发响应头时 | 收到响应头时；带 `peer` |
| SERVER_MESSAGE | 每条响应消息（压缩前） | 每条收到的消息（解压后） |
| SERVER_TRAILER | 调用结束（Trailers-Only 时只有这一条） | 调用结束；Trailers-Only 时带 `peer` |
| CANCEL | 客户端 RST_STREAM / 连接断开 | 本地结束：调用方 `cancel`、deadline 到期、`forget` 放弃 |

- metadata 只记用户 metadata：传输层的头（伪头、`content-type`、`te`、`grpc-encoding` 等）和 `grpc-` 开头的
  键不记，`grpc-trace-bin` 例外。`-bin` 的值记原始字节。
- `h:N`：一条 header / trailer 里 metadata 条目按顺序累加 `key + value` 的字节数，超过 N 的条目及之后的都丢掉，
  `payload_truncated = true`。method、authority、timeout、状态不受限制。
- `m:N`：消息数据只留前 N 字节，`length` 是原长，截断时 `payload_truncated = true`。
- `timeout` 是剩余时间（客户端按 deadline 算，服务端按 `grpc-timeout`）；没有 deadline 时不填。
- Trailer 的 `status_details` 是 `grpc-status-details-bin` 的原始字节。
- 客户端在调用层记录（与 grpc-java 的拦截器位置相同）：重试、hedging、透明重试看不到，只记应用看到的一次调用。
- 在 init 里就被拒绝的请求（405 / 415 / unimplemented 等）不记：那时还没有确定的方法。

## 3. 实现

- `bg_binlog`（`beamai_grpc`）：解析过滤器、按方法取配置（`config/2`）、建调用状态（`new_call/3`）、各事件的
  函数（`client_header/6`、`message/3`、`half_close/1`、`server_header/3`、`trailer/6`、`cancel/1`：建 `GrpcLogEntry`
  map → `grpc_binlog_v1_binarylog_pb` 编码 → 写 sink）。没有配置时调用状态是 `undefined`，这些函数直接返回，
  热路径只多一次比较。sink 抛错只打 warning，不影响调用。
- `bg_binlog_file`：gen_server，持有文件句柄，`write/2` cast 过来追加。
- `grpc/binlog/v1/binarylog.proto` 随 `beamai_protobuf` 的内置 proto 分发，`scripts/bootstrap.sh` 生成
  `grpc_binlog_v1_binarylog_pb` 到 `beamai_grpc`。
- 服务端：`bgs_stream` 在流状态里放调用状态，在 `start`（CLIENT_HEADER）、`data1`（每条请求、半关闭）、
  `headers`（SERVER_HEADER）、发送帧时（SERVER_MESSAGE，从帧里取出并解压）、`finish`（SERVER_TRAILER）、
  `terminate`（CANCEL）记录。
- 客户端：`bgc_call` 把调用状态放在调用方进程字典里（`{bgc_binlog, Id}`，所有 API 都在 owner 进程里执行），
  对端地址只在记录时用 `gun:info/1` 查。在开调用、`send`、`close_send`、提交的那次尝试收到响应头、
  `recv` 交出消息、调用结束、`cancel` 时记录；调用结束时还没交给调用方的消息先记上再记 trailer。本地结束的调用
  （`cancel`、deadline 到期、`forget`）只记 CANCEL，不记服务端没发过的 trailer（与 grpc-go 一致）；其他本地错误
  （解码失败等）照常记 SERVER_TRAILER。重试时，被丢弃的 Trailers-Only 尝试的 peer 不带到最终的 trailer 上。
- 服务端的 authority 取 cowboy 拆开的 host / port 拼回 `host:port`，与客户端一致。
- 测试：`bg_binlog_tests`（过滤器、优先级、截断、条目内容、文件 sink）、`bgc_SUITE` 的 `binlog` 组（本仓服务端与客户端
  同时记录，两边条目对照；Trailers-Only、取消、排除、选项错误）。
