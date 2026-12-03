# M8 服务端（cowboy）

设计：[grpc-server.md](../designs/grpc-server.md)

- ☑ **M8-01** 原型（先做，确定可行性）：自定义 `cowboy_stream` 处理器，h2c 上跑通 unary；验证 `{flow, N}` 手动补窗口、`{alarm, _, on/off}` 发送背压、Trailers-Only、RST_STREAM 触发 terminate。结论写进 grpc-server.md §10。
- ☑ **M8-02** `beamai_grpc_server:start/stop/child_spec`，tcp / tls（ALPN h2），服务注册表（persistent_term）。
- ☑ **M8-03** `bgs_stream`：init 校验（405、415、te、unimplemented、超时、编码、auth）→ spawn handler → data 拆帧 → info 命令转换 → terminate 取消。
- ☑ **M8-04** handler 进程与四种调用方式；`bgs_stream_ref`（recv / send / send_headers / set_trailers）；`bgs_ctx`。
- ☑ **M8-05** deadline：定时器、杀 handler、回 deadline_exceeded。
- ☑ **M8-06** 错误：`{error, Err}` / throw 两种形式、崩溃回 unknown 不泄露原因、details-bin。
- ☑ **M8-07** 压缩协商与响应头 accept-encoding；消息大小上限。
- ☑ **M8-08** 拦截器链（unary、流的 on_send / on_recv 钩子）。
- ☑ **M8-09** keepalive 第一版映射（grpc-server.md §7 第 1 点）、`max_concurrent_streams`。
- ☑ **M8-10** 优雅停机。
- ☑ **M8-11** telemetry 事件。
- ☑ **M8-12** ct：用 gun 写的裸测试客户端逐条验证线上协议（头部顺序、Trailers-Only、415、te 缺失、超大消息、取消、deadline）。

验收：ct 全绿；M8-01 结论已记录。

## 结果（2026-12-03）

- 模块：`beamai_grpc_server`（`start/2`、`stop/1`、`child_spec/2`、`port/1`）、`bgs_registry`、`bgs_stream`
  （`cowboy_stream` 处理器）、`bgs_handler`（handler 进程）、`bgs_stream_ref`、`bgs_ctx`。
- M8-01 原型的结论与实现上的出入写进了 grpc-server.md §10、§11。要点：`{flow, N}` 手动补窗口、
  `{alarm, _, on/off}` 发送背压、Trailers-Only（`{response, 200, H, <<>>}`）、RST_STREAM → `terminate/3`
  都按设计可用；h2 下 cowboy 发 trailers 并不依赖请求的 `te`（设计稿原来的理由不对），仍按设计拒绝缺
  `te` 的请求（与 grpc-java 一致）。
- M8-09 只做了 `max_connection_idle` → cowboy `idle_timeout`（缺省改成不限：cowboy 的缺省 60 s 会关掉
  安静的长流）和 `max_concurrent_streams`；`min_recv_ping_interval_without_data` 没有映射（换算成 cowboy
  的整体帧速率太粗），cowboy 自己的帧速率 / 取消速率保护照旧，留到 M11 之后按 §7 第 2 点处理。
- 测试（M8-12）：`bgs_SUITE` 44 个，客户端是裸 gun，直接看 HTTP/2 的头、DATA、trailers：
  - 协议：unary 线上形态、Trailers-Only、405、415、缺 te → 400、任意 `+subtype`、未知 subtype、
    `+json`、未实现方法、响应不带 user-agent；
  - 四种调用、bidi 交替收发、服务端提前结束（trailers + RST_STREAM NO_ERROR）、unary 消息条数、metadata（含 `-bin`）；
  - 错误：details、throw、崩溃不泄露原因、非法返回值、发过消息后出错；
  - 上限：帧头声明超限立刻回、解压后超限、发送超限、请求头超限；
  - 背压：handler 不取消息 1 s，邮箱里只有 32/160 条（约 2 MiB）随后全部收到；客户端不读时 handler
    只交出 17/200 条（`stream_buffer_full` 告警生效，这条也是 §10 要求的 cowboy 升级回归测试）；
  - deadline（handler 被结束）、已过期、非法 timeout、客户端取消（handler 以 `{shutdown, cancelled}` 退出）、
    请求压缩、响应压缩协商、未知编码、拦截器顺序、流拦截器钩子、auth、telemetry；
  - 优雅停机（进行中的 RPC 做完、之后连不上）、重复 stop、空闲超时、TLS + ALPN、`child_spec/2`。
  - 连跑 5 遍稳定。
- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 149/149，ct 103/103，proper 5/5。
