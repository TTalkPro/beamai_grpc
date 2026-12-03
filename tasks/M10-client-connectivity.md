# M10 客户端连接管理

设计：[grpc-client.md](../designs/grpc-client.md) §2、§3、§4、§6

- ☑ **M10-01** 连接退避（1 s、×1.6、±20%、上限 120 s、min_connect_timeout 20 s），时钟可注入以便测试。
- ☑ **M10-02** GOAWAY 处理：转入 idle、last-stream-id 之后的流透明重试；channel 空闲超时。
- ☑ **M10-03** target 解析：dns:/// 、ipv4:、ipv6:、unix:、unix-abstract:；`bgc_resolver` behaviour + dns（刷新、最小间隔）+ static。
- ☑ **M10-04** `bgc_lb` behaviour：pick_first（A62）、round_robin（atomics 计数）。
- ☑ **M10-05** wait-for-ready 语义。
- ☑ **M10-06** keepalive（A8）：自己发 ping、permit_without_calls、超时断连、收到 too_many_pings 后间隔翻倍。
- ☑ **M10-07** service config 解析（JSON）：loadBalancingConfig、methodConfig（timeout、waitForReady、消息大小）。
- ☑ **M10-08** retryPolicy（A6）+ retryThrottling + pushback + 透明重试 + `grpc-previous-rpc-attempts` + 请求缓存上限。
- ☑ **M10-09** 故障注入 ct（grpc-client.md §8 列出的各项）。

验收：故障注入 ct 全绿。

## 结果（2026-12-03）

- 新模块：`bgc_resolver`（behaviour + target 解析 + 自定义 scheme 登记）、`bgc_resolver_dns`、
  `bgc_resolver_static`、`bgc_lb`（behaviour）、`bgc_lb_pick_first`（A62）、`bgc_lb_round_robin`、
  `bgc_service_config`。重写：`bgc_channel`（解析、策略、选择器、排队、空闲）、`bgc_subchannel`
  （unix socket、keepalive、GOAWAY、进行中调用计数、telemetry）、`bgc_call`（多次尝试、A6 重试、
  透明重试、提交与缓存）。
- 实现记录与出入写进 grpc-client.md §10。最大的限制：**gun 不把 GOAWAY 告诉连接的 owner**，只在
  受影响的流上报错，debug data 也拿不到。所以 GOAWAY 靠流上的 `{goaway, Code, _}` / `closing` 发现，
  too_many_pings 按错误码 `enhance_your_calm` 判断；没有流受影响的 GOAWAY（例如空闲连接上）
  要等连接断开才知道，too_many_pings 在那种情况下发现不了。
- 测试：
  - eunit `bgc_tests` 40 个：target 解析（各 scheme、IPv6、unix / 抽象、自定义 scheme）、
    service config（lb、method config 三级匹配、Duration、retryPolicy 校验与 maxAttempts 封顶、
    throttling、10 种非法配置）、退避；
  - ct `bgc_conn_SUITE` 29 个（脚本化假服务端 `bgc_fake_h2` 注入 GOAWAY / RST / PING，其余对本仓服务端）：
    - 透明重试：GOAWAY（last-stream-id 0）、REFUSED_STREAM，第二次请求带 `grpc-previous-rpc-attempts: 1`；
    - retryPolicy：重试到成功（头依次为无 / 1 / 2）、不可重试的状态、maxAttempts、pushback 为负不重试、
      pushback 300 ms 生效、已提交不重试、throttling（4 个令牌：第一次调用 2 次尝试，第二次 1 次）、
      超过缓存上限不重试、client streaming 重试时消息原样重放；
    - keepalive：不回 PING 时 < 2 s 断开（调用 unavailable）、没有调用不发、`permit_without_calls` 时发、
      too_many_pings 后进行中的调用透明重试且间隔 100 → 200 ms；
    - 退避：initial 100 ms、×2、无抖动时实测尝试间隔 101 / 201 / 401 ms；连接被杀后回 idle 再重连；
      空闲超时断开连接并能恢复；round_robin 10 次调用两个服务端各 5 次；服务端优雅停机时进行中的调用完成；
    - 命名：`dns:///localhost:port`、unix socket、自定义解析器在连接断开后重新解析换到新地址、
      解析失败时 transient_failure 且等就绪的调用在恢复后成功；
    - service config：method timeout、waitForReady（调用参数可覆盖）、maxResponseMessageBytes、
      非法 service config / target 时 `start_channel` 返回错误。
  - M9 的 `bgc_SUITE` 38 个在重写后照常全过。
  - 客户端两个 suite 加服务端 suite 合跑：修掉两个竞态后连跑 9 遍稳定（见 §10）。
- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 189/189，ct 170/170，proper 5/5；`bootstrap.sh --check`、
  `check-examples.sh` 通过。
