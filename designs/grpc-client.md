# beamai_grpc_client：gRPC 客户端设计（gun）

状态：草案（2026-12-02）
上级：[00-overview.md](00-overview.md)，公共部分见 [grpc-common.md](grpc-common.md)
规范：connection-backoff.md、keepalive.md（A8）、wait-for-ready.md、service_config.md、load-balancing.md、naming.md、gRFC A6（重试）、A62（pick_first）

## 1. 架构

```
beamai_grpc_client_sup
 └─ bgc_channel_sup（每个 channel 一个，one_for_all）
      ├─ bgc_channel       gen_statem：聚合连接状态、service config、选择器
      ├─ bgc_resolver      名字解析进程（dns 时定期刷新）
      └─ bgc_subchannel_sup
           └─ bgc_subchannel  gen_statem：每个地址一个，持有一个 gun 连接
```

- 调用路径：调用方 → `bgc_channel:pick/2`（从 `persistent_term` 读当前选择器，不经过 channel 进程，避免成为瓶颈）→ 拿到 subchannel 对应的 gun pid → **调用方进程直接** `gun:headers/data`，gun 的回复也直接发到调用方进程（`reply_to => self()`）。
- 好处：数据面不经过 channel 和 subchannel 进程，没有中转瓶颈。代价是调用方进程要处理 gun 的消息，由 `bgc_call` 模块封装成同步 API 和流 API，调用方不用自己写 receive。

## 2. 连接状态机

subchannel 状态：`idle → connecting → ready → transient_failure → idle`，另有 `shutdown`。

- `connecting`：`gun:open(Host, Port, #{protocols => [http2], retry => 0, transport, tls_opts, http2_opts})`，然后等 `gun_up`。连接超时取 `max(min_connect_timeout = 20 s, 当前退避)`。
- 退避（connection-backoff.md）：初始 1 s，倍数 1.6，抖动 ±20%，上限 120 s。
- 收到 `gun_down` 或 GOAWAY：转入 `idle`，下一次 pick 时再触发重连（与 grpc-go 一致：断开后进 IDLE，而不是马上重连）。GOAWAY 里 last-stream-id 之后的流由 gun 回 `{goaway, ...}`，这些流可以透明重试，因为服务端确认没有处理过。
- channel 状态由 subchannel 状态聚合：任一 ready 即为 ready；否则有任一 connecting 即为 connecting；全部 transient_failure 即为 transient_failure。状态变化发 telemetry 事件。
- channel 空闲：`idle_timeout`（缺省 30 min）内没有 RPC，就关闭所有 subchannel，进入 idle。

## 3. 名字解析与负载均衡

- target 写法：`dns:///host:port`（缺省 scheme）、`ipv4:1.2.3.4:50051,1.2.3.5:50051`、`ipv6:[::1]:50051`、`unix:/path`、`unix-abstract:name`。也接受直接写 `[{Host, Port}]` 列表。
- `bgc_resolver` 是 behaviour，内置 dns（`inet_res`，定期刷新并且尊重最小刷新间隔 30 s）和 static 两种。用户可以注册自定义 scheme。
- 负载均衡策略是 behaviour `bgc_lb`：
  - `pick_first`（缺省，按 A62）：地址列表依次尝试，用第一个连上的；可选在解析结果更新时打乱顺序。
  - `round_robin`：每个地址一个 subchannel，在 ready 的 subchannel 之间轮询；轮询计数器用 `atomics`。
- 选择器（picker）是不可变数据，存进 `persistent_term`；只在 subchannel 状态变化时重建，写入频率很低，适合 `persistent_term`。
- 没有 ready 的 subchannel 时：
  - wait-for-ready 为 false（缺省）：transient_failure 时立刻以 unavailable 失败；connecting 或 idle 时排队等待，直到 deadline。
  - wait-for-ready 为 true：一直排队，直到 ready 或 deadline。
  - 排队用 channel 进程里的等待队列实现，channel 状态变为 ready 时通知等待者。

## 4. keepalive（A8）

不用 gun 自带的 `keepalive` 选项，因为它不管有没有调用都按固定间隔发，可能被服务端以 ENHANCE_YOUR_CALM 踢掉。改由 subchannel 自己实现：

- `keepalive_time`（缺省关闭）：到时间后，满足以下任一条件就发 `gun:ping/2`：有进行中的调用，或者打开了 `permit_without_calls`。
- `keepalive_timeout`（缺省 20 s）：在这个时间内没收到 `ping_ack`，就关闭连接，进行中的调用以 unavailable 结束。
- 收到 GOAWAY ENHANCE_YOUR_CALM 且 debug data 为 `too_many_pings` 时，`keepalive_time` 翻倍。
- 进行中调用的计数：用一个 `counters` 记录，调用方开始和结束 RPC 时增减，subchannel 读它。

## 5. API

```erlang
%% channel
beamai_grpc_client:start_channel(Name, Target, #{
    transport => tcp | tls, tls_opts => [...],
    lb_policy => pick_first | round_robin,
    service_config => Map | JsonBinary,        % 也可以从 dns TXT 获取（A2，后续）
    compression => <<"gzip">> | undefined,
    max_recv_message_size, max_send_message_size,
    keepalive => #{time, timeout, permit_without_calls},
    unary_interceptors, stream_interceptors,
    user_agent_prefix, http2_opts}) -> {ok, pid()}.
beamai_grpc_client:stop_channel(Name).
beamai_grpc_client:state(Name) -> idle | connecting | ready | transient_failure | shutdown.

%% 调用（生成的 client 桩是对这些函数的薄封装）
bgc:unary(Channel, MethodDef, Req, Opts) ->
    {ok, Resp, #{headers := Md, trailers := Md}} | {error, grpc_error()}.
Opts :: #{deadline => Ms | {abs, MonoMs}, timeout => Ms, metadata => Md,
          wait_for_ready => boolean(), compression => binary(), codec => module()}

bgc:stream(Channel, MethodDef, Opts) -> {ok, S} | {error, grpc_error()}.
bgc:send(S, Msg [, #{compress => boolean()}]) -> ok | {error, _}.  % 有背压：已发未确认超过阈值时阻塞
bgc:close_send(S) -> ok.
bgc:recv(S, Timeout) -> {ok, Msg} | {headers, Md} | eos | {error, grpc_error()}.
bgc:recv_all(S, Timeout) -> {ok, [Msg], Trailers} | {error, _}.
bgc:cancel(S) -> ok.                                      % 发 RST_STREAM CANCEL
bgc:headers(S, Timeout) / bgc:trailers(S).
```

- 流句柄 S 绑定在创建它的进程上（gun 的消息只发给这个进程）；在其它进程上使用直接报错。
- 发送方向的背压：gun 的 `gun:data/4` 是 cast，没有反馈。`bgc_call` 记录已交给 gun 但还没写出 socket 的字节数（`gun:stream_info/2` 提供窗口信息，无法精确，取近似值）。超过阈值（缺省 1 MiB）时让调用方 sleep 一小段并重新检查。精确方案留给 M11 评估，候选是给 gun 用 `event_handler` 统计 DATA 帧的实际发送量。
- 接收方向的背压：开流时用 `flow => InitialWindow` 关闭 gun 的自动补窗口，调用方每 `recv` 一条消息就 `gun:update_flow/3`。
- **deadline**：
  - 生效值取调用参数、service config 的 timeout、拦截器修改后的值三者里最早的。
  - 发送时换算成 `grpc-timeout`。
  - 本地设定时器，到期后 `gun:cancel`，返回 deadline_exceeded。
  - **不设任何缺省超时**。

## 6. service config（A2 / A6 子集）

支持 JSON 格式（`service_config.proto` 的 JSON 映射）中的：
- `loadBalancingConfig`：pick_first、round_robin。
- `methodConfig[]`：按 `name: [{service, method}]` 匹配，支持服务级通配；字段包括 `timeout`、`waitForReady`、`maxRequestMessageBytes`、`maxResponseMessageBytes`、`retryPolicy`。
- `retryThrottling`：token bucket。

retryPolicy（A6）：
- 参数：`maxAttempts`（上限 5）、`initialBackoff`、`maxBackoff`、`backoffMultiplier`、`retryableStatusCodes`。
- 只要还没有收到响应头，就可以重试。为此要缓存已发送的请求消息，缓存上限缺省 256 KiB，超过后放弃重试。
- 服务端返回 `grpc-retry-pushback-ms` 时，按它给的时间等待；值为负表示不要重试。
- **透明重试**：REFUSED_STREAM 和 GOAWAY 之后未处理的流，不计入 maxAttempts。
- 重试次数写进请求头 `grpc-previous-rpc-attempts`。
- hedging 留到 M12。

## 7. 拦截器

形状同 [grpc-common.md](grpc-common.md) §6：
- unary：`fun(Req, Ctx, Info, Next)`，Ctx 里可以改 metadata 和 deadline。
- 流：拦截器拿到流句柄，可以包上 `on_send` / `on_recv` 钩子。

## 8. 测试

- ct：本仓 server ↔ client，覆盖四种调用方式、deadline、取消、大消息、压缩、metadata（含 -bin）、错误详情、上限。
- 故障注入：
  - 服务端 GOAWAY；
  - 杀死连接后自动转入 idle，再次调用时重连；
  - 退避时间符合 1.6 倍增长加抖动（用可注入的时钟测）；
  - keepalive 超时会断开连接；
  - REFUSED_STREAM 时透明重试；
  - retryPolicy 只对可重试的状态码重试；
  - wait-for-ready 在服务端起来之后成功。
- 互通：用 grpc-go 的 interop server（docker）跑本仓 client，用例同 [00-overview.md](00-overview.md) §6。
