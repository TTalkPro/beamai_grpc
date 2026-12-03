# M9 客户端基础（gun）

设计：[grpc-client.md](../designs/grpc-client.md) §1、§2（基础部分）、§5、§7

- ☑ **M9-01** 监督树：`beamai_grpc_client_sup` → `bgc_channel_sup`（channel + subchannel_sup）。
- ☑ **M9-02** `bgc_subchannel`：gun 连接，idle / connecting / ready / transient_failure 状态，`retry => 0`；先只支持静态地址。
- ☑ **M9-03** `bgc_channel`：聚合状态、`persistent_term` 选择器（先做 pick_first）、等待队列。
- ☑ **M9-04** `bgc_call`：unary；请求头（顺序、te、grpc-timeout、user-agent、accept-encoding、metadata）；响应解析（Trailers-Only、HTTP 状态合成、RST 映射、details-bin）。
- ☑ **M9-05** 流 API：stream / send / close_send / recv / recv_all / cancel / headers / trailers；接收方向用 `update_flow` 做背压；发送方向做近似背压；流句柄绑定所属进程。
- ☑ **M9-06** deadline（只由调用方设置，不加缺省值）；本地定时器到期 → cancel。
- ☑ **M9-07** 压缩、消息大小上限、拦截器。
- ☑ **M9-08** ct：与 M8 的 server 互通，覆盖四种调用方式和全部错误路径。

验收：ct 全绿。

## 结果（2026-12-03）

- 模块：`beamai_grpc_client`（`start_channel/3`、`stop_channel/1`、`child_spec/3`、`state/1`、
  `parse_target/1`）、`beamai_grpc_client_app` / `_sup`、`bgc_channel_sup`、`bgc_subchannel_sup`、
  `bgc_channel`（pick_first + 等待队列 + `persistent_term` 选择器）、`bgc_subchannel`（gun 连接状态机）、
  `bgc_backoff`（connection-backoff.md，随机数可注入）、`bgc`（调用 API，桩转调它）、`bgc_call`（实现）。
- 实现上的取舍与设计稿的出入写进了 grpc-client.md §9。要点：gun 的 `flow` 按 DATA 帧计数，接收
  窗口按 16 KiB 一帧换算；发送背压是近似的（每 1 MiB 与 gun 同步一次，gun 内部排队的数据没有上限）。
- 桩生成器顺带改了一处：server streaming 桩在 `bgc:send/2` 失败（例如超过发送上限）时返回错误，
  原来是 `ok = ` 匹配失败崩溃。
- 测试：
  - eunit `bgc_tests`（13）：target 解析、退避序列（1 s × 1.6、抖动两端、120 s 封顶、20 s 最小连接超时、重置）；
  - ct `bgc_SUITE`（38），对本仓 M8 服务端：
    - 调用：unary（经生成的桩）、metadata（含 `-bin`）往返、`+json`、server streaming（headers 事件、
      eos 粘住、trailers）、空 server streaming（Trailers-Only，`headers/2` 给 `[]`）、client streaming、
      bidi 交替收发、服务端提前结束（之后 `send` 返回同一个错误）、unary 方法走流 API；
    - 错误：details、throw、崩溃（不泄露原因）、未实现方法、未知服务、非 gRPC 的 HTTP 响应
      （404 → unimplemented、503 → unavailable、401 → unauthenticated、500 → unknown，unary 与流两条路径）、
      不存在的 channel、跨进程使用句柄、非法 metadata；
    - deadline（本地到期 < 2 s 返回，服务端 handler 也被结束）、开始前已过期、`timeout` 与 `deadline` 取早的、
      取消（服务端 handler 被结束，邮箱里不留 gun 消息）、请求压缩（含单次覆盖、单条不压缩、不支持的算法）、
      响应压缩、接收上限、发送上限、拦截器顺序与加 metadata、流拦截器钩子、telemetry；
    - 背压：调用方 1 s 不 recv 时邮箱里只有 1024 KiB 的 DATA（64 帧），之后 200 条全部收到；
      100 × 64 KiB 的 client streaming；
    - 连接：状态 idle → ready、连不上立刻 unavailable 并进 transient_failure、wait-for-ready 在服务端
      起来后成功、wait-for-ready 到 deadline、服务端重启后重连、进行中调用遇到断开 → unavailable、
      pick_first 跳过连不上的地址、`stop_channel`、TLS。
  - 与 `bgs_SUITE` 一起连跑 3 遍稳定。
- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 162/162，ct 141/141，proper 5/5；`bootstrap.sh --check`、
  `check-examples.sh` 通过。
