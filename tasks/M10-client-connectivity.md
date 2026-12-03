# M10 客户端连接管理

设计：[grpc-client.md](../designs/grpc-client.md) §2、§3、§4、§6

- ☐ **M10-01** 连接退避（1 s、×1.6、±20%、上限 120 s、min_connect_timeout 20 s），时钟可注入以便测试。
- ☐ **M10-02** GOAWAY 处理：转入 idle、last-stream-id 之后的流透明重试；channel 空闲超时。
- ☐ **M10-03** target 解析：dns:/// 、ipv4:、ipv6:、unix:、unix-abstract:；`bgc_resolver` behaviour + dns（刷新、最小间隔）+ static。
- ☐ **M10-04** `bgc_lb` behaviour：pick_first（A62）、round_robin（atomics 计数）。
- ☐ **M10-05** wait-for-ready 语义。
- ☐ **M10-06** keepalive（A8）：自己发 ping、permit_without_calls、超时断连、收到 too_many_pings 后间隔翻倍。
- ☐ **M10-07** service config 解析（JSON）：loadBalancingConfig、methodConfig（timeout、waitForReady、消息大小）。
- ☐ **M10-08** retryPolicy（A6）+ retryThrottling + pushback + 透明重试 + `grpc-previous-rpc-attempts` + 请求缓存上限。
- ☐ **M10-09** 故障注入 ct（grpc-client.md §8 列出的各项）。

验收：故障注入 ct 全绿。
