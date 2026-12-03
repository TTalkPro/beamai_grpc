# M9 客户端基础（gun）

设计：[grpc-client.md](../designs/grpc-client.md) §1、§2（基础部分）、§5、§7

- ☐ **M9-01** 监督树：`beamai_grpc_client_sup` → `bgc_channel_sup`（channel + subchannel_sup）。
- ☐ **M9-02** `bgc_subchannel`：gun 连接，idle / connecting / ready / transient_failure 状态，`retry => 0`；先只支持静态地址。
- ☐ **M9-03** `bgc_channel`：聚合状态、`persistent_term` 选择器（先做 pick_first）、等待队列。
- ☐ **M9-04** `bgc_call`：unary；请求头（顺序、te、grpc-timeout、user-agent、accept-encoding、metadata）；响应解析（Trailers-Only、HTTP 状态合成、RST 映射、details-bin）。
- ☐ **M9-05** 流 API：stream / send / close_send / recv / recv_all / cancel / headers / trailers；接收方向用 `update_flow` 做背压；发送方向做近似背压；流句柄绑定所属进程。
- ☐ **M9-06** deadline（只由调用方设置，不加缺省值）；本地定时器到期 → cancel。
- ☐ **M9-07** 压缩、消息大小上限、拦截器。
- ☐ **M9-08** ct：与 M8 的 server 互通，覆盖四种调用方式和全部错误路径。

验收：ct 全绿。
