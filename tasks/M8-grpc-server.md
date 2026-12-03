# M8 服务端（cowboy）

设计：[grpc-server.md](../designs/grpc-server.md)

- ☐ **M8-01** 原型（先做，确定可行性）：自定义 `cowboy_stream` 处理器，h2c 上跑通 unary；验证 `{flow, N}` 手动补窗口、`{alarm, _, on/off}` 发送背压、Trailers-Only、RST_STREAM 触发 terminate。结论写进 grpc-server.md §10。
- ☐ **M8-02** `beamai_grpc_server:start/stop/child_spec`，tcp / tls（ALPN h2），服务注册表（persistent_term）。
- ☐ **M8-03** `bgs_stream`：init 校验（405、415、te、unimplemented、超时、编码、auth）→ spawn handler → data 拆帧 → info 命令转换 → terminate 取消。
- ☐ **M8-04** handler 进程与四种调用方式；`bgs_stream_ref`（recv / send / send_headers / set_trailers）；`bgs_ctx`。
- ☐ **M8-05** deadline：定时器、杀 handler、回 deadline_exceeded。
- ☐ **M8-06** 错误：`{error, Err}` / throw 两种形式、崩溃回 unknown 不泄露原因、details-bin。
- ☐ **M8-07** 压缩协商与响应头 accept-encoding；消息大小上限。
- ☐ **M8-08** 拦截器链（unary、流的 on_send / on_recv 钩子）。
- ☐ **M8-09** keepalive 第一版映射（grpc-server.md §7 第 1 点）、`max_concurrent_streams`。
- ☐ **M8-10** 优雅停机。
- ☐ **M8-11** telemetry 事件。
- ☐ **M8-12** ct：用 gun 写的裸测试客户端逐条验证线上协议（头部顺序、Trailers-Only、415、te 缺失、超大消息、取消、deadline）。

验收：ct 全绿；M8-01 结论已记录。
