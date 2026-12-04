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
  - `weighted_round_robin`（gRFC A58，M12）：同 round_robin，按后端 ORCA 报告的负载加权，见 designs/orca.md。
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
    lb_policy => pick_first | round_robin | weighted_round_robin,
    service_config => Map | JsonBinary,        % 缺省配置；dns_service_config => true 时以 TXT 记录为准（A2，§12）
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
- `loadBalancingConfig`：pick_first、round_robin、weighted_round_robin（designs/orca.md）。
- `methodConfig[]`：按 `name: [{service, method}]` 匹配，支持服务级通配；字段包括 `timeout`、`waitForReady`、`maxRequestMessageBytes`、`maxResponseMessageBytes`、`retryPolicy`、`hedgingPolicy`。
- `retryThrottling`：token bucket。

retryPolicy（A6）：
- 参数：`maxAttempts`（上限 5）、`initialBackoff`、`maxBackoff`、`backoffMultiplier`、`retryableStatusCodes`。
- 只要还没有收到响应头，就可以重试。为此要缓存已发送的请求消息，缓存上限缺省 256 KiB，超过后放弃重试。
- 服务端返回 `grpc-retry-pushback-ms` 时，按它给的时间等待；值为负表示不要重试。
- **透明重试**：REFUSED_STREAM 和 GOAWAY 之后未处理的流，不计入 maxAttempts。
- 重试次数写进请求头 `grpc-previous-rpc-attempts`。

hedgingPolicy（A6，与 retryPolicy 互斥）：
- 参数：`maxAttempts`（含第一次，上限 5，缺省非法）、`hedgingDelay`（毫秒，缺省 0）、
  `nonFatalStatusCodes`（缺省空表）。
- 第一次请求立刻发出；之后每隔 `hedgingDelay` 再发一条并行尝试，最多 `maxAttempts` 条。
  `hedgingDelay` 为 0 时所有尝试立即发出。
- 任一尝试收到响应头即**提交**（commit）：取消其余还在飞的尝试、取消 hedge 定时器、清空重放缓冲。
- Trailers-Only 的失败若状态码在 `nonFatalStatusCodes` 里，只结束该尝试并继续等其它 hedge；
  否则视为致命失败，取消其余尝试并返回错误。
- 请求体缓存在各尝试间共享：后发的 hedge 在新流上重放已发出的消息（受 256 KiB 上限约束），
  发送方向已关闭的补 END_STREAM。
- `grpc-previous-rpc-attempts` 记累计尝试数（hedge 与透明重试都计入）。
- `retryThrottling` 同时约束 hedge：令牌不足（≤ maxTokens / 2）时不再发新的 hedge。
- 非致命失败带 `grpc-retry-pushback-ms`：合法值把下一条 hedge 改在这么多毫秒后发；负数或不合法
  则不再发新的 hedge（还在飞的照旧）。
- 缓存超过上限即提交：只留最早发出的那条尝试，其余取消。
- 所有尝试都非致命失败、下一条还没到点时，`send` 只写缓存，由下一条 hedge 重放。
- 所有尝试都失败且不会再有新的 hedge 时，返回最后一次的错误。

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

## 9. M9 实现记录（2026-12-03）

范围：§1、§2 的连接状态机（静态地址）、§3 的 pick_first、§5、§7。名字解析、round_robin、keepalive、
channel 空闲、service config / 重试、透明重试在 M10。

**gun 的事实**（gun 2.8.0）：

- `flow` 按 **DATA 帧**计数（`gun_data_h` 每帧减 1），不是字节。`bgc_call` 开流时给
  `recv_window div 16384` 帧（gun 缺省 `max_frame_size_received` 16 KiB），调用方取走消息后按帧数
  `update_flow`。实测调用方 1 s 不 recv 时邮箱里 1024 KiB（64 帧）。
- gun 缺省的接收窗口是 8 MB（流和连接都是）。channel 缺省改成流 1 MiB、连接 8 MiB（`http2_opts` 可覆盖），
  否则对端在 flow 用完后还能再发 8 MB。
- 连接断开（`gun_down`）只通知连接的 owner（subchannel），不通知各流的 `reply_to`；所以调用方开流时
  monitor gun 进程（`retry => 0` 时 gun 断开即退出），`DOWN` → `unavailable`。
- `gun:stream_info/2` 不带任何缓冲信息；cow_http2_machine 的 `get_stream_local_buffer_size` 没有经 gun 暴露。

**与 §5 的出入**：

- 发送背压：每交给 gun `send_buffer`（缺省 1 MiB）字节做一次 `gun:stream_info/2` 同步，只保证 gun 的邮箱
  不无限堆积；gun 给出 `local_buffer_size` 时还会等它降到 `send_buffer` 以下（§11）。
- 本地结束的流（取消、deadline、本地出错）`gun:cancel` 后再与 gun 同步一次并 `gun:flush/1`，不在调用方
  邮箱里留残余消息；正常结束的流不需要。
- `recv` 的 `{headers, Md}` 事件按 §5 保留；Trailers-Only 的响应没有这个事件（`headers/2` 返回 `{ok, []}`）。
  本地的非 gRPC 结果用原子：`{error, timeout}`（recv 的等待超时，流不受影响）、`{error, closed}`、
  `{error, not_finished}`。
- 句柄的可变状态在调用方的进程字典里；结束的流只保留最近 32 个，unary 用完即删。
- 拦截器：unary 的 `Next(Req, Ctx)` 返回 `bgc:unary/4` 的结果形状；流拦截器拿到的是**还没开**的句柄，
  可以改 Ctx（metadata、deadline）和挂钩子，最里层的 `Next` 才发请求头。
- `bgc_channel` 在 `handle_continue` 里到父监督者找兄弟 `bgc_subchannel_sup`；subchannel 是 temporary，
  崩了由 channel 在同一地址重建。
- pick_first：一轮一个连接按顺序试；一轮失败后进 `transient_failure`，各地址退避到期回 `idle` 时立刻再连
  （A62 的粘性 transient_failure）。用着的连接断了 channel 回 `idle`，有排队的调用就马上开始新一轮。
- 选择器在 `persistent_term`（`{bgc_channel, Name}`）里，内容是 `#{channel, state, conn, config}`：channel
  级配置也放这里，调用方不必再问 channel 进程。

## 10. M10 实现记录（2026-12-03）

**gun 的限制**（gun 2.8.0）：

- **GOAWAY 不通知连接的 owner**。gun 收到 GOAWAY 后只做两件事：last-stream-id 之后的流回
  `{gun_error, _, Ref, {goaway, Code, Human}}`；之后新开的流回 `{gun_error, _, Ref, closing}`。debug data
  丢掉了。所以：
  - §2 的"收到 GOAWAY 转入 idle"由调用方触发：`bgc_call` 看到这两种错误时同步告诉 subchannel
    （`bgc_subchannel:goaway/3`），subchannel 丢开这个连接（不关，让 gun 做完进行中的流）回 idle；
  - §4 的 too_many_pings 只能按错误码 `enhance_your_calm` 判断，而且只有在有流被这个 GOAWAY 取消时
    才看得到；空闲连接上的 GOAWAY 要等连接断开才知道，too_many_pings 在那种情况下发现不了；
  - gun 在没有剩余流时收到 GOAWAY 会立刻断开，subchannel 的 `gun_down` 可能比调用方的报告先到：
    subchannel 记住最近的连接，按它记 too_many_pings（每个连接最多翻倍一次）。
  - 根治要靠 gun 提供 GOAWAY 通知。`patches/gun-2.8.0-notify-goaway.patch` 是对 gun 2.8.0 的补丁：新的
    http2 选项 `notify_goaway`（照 `notify_settings_changed` 的做法，缺省关），收到 GOAWAY 时给 owner 发
    `{gun_notify, ConnPid, goaway, #{last_stream_id, error_code, debug_data}}`。**仓主定（2026-12-04）：
    依赖改用 fork https://github.com/TTalkPro/gun 的 tag `2.8.0-patch`（含这个补丁）。这个 tag 基于 gun master，
    要配 cowlib master，所以 beamai_grpc_client 同时依赖 cowlib 的 master 分支（cowboy 也一起用它，lock 钉提交）；
    开发阶段先这样，发布前再定。补丁也向上游提 PR。**
  - subchannel 已经支持这个通知：启动时用 `gun_http2:check_options(#{notify_goaway => true})` 探测，
    gun 认这个选项才打开（不认的 gun 给了会让 `gun:open` 报 options 错误）。打开后：收到通知就回
    idle，空闲连接上的 GOAWAY 也能发现；too_many_pings 按 A8 要求 `enhance_your_calm` 且 debug data 是
    `too_many_pings`；流上的报告只用来在通知到达之前不再选这个连接。`bgc_subchannel:info/1` 的
    `goaway_notify` 给出当前是哪种方式。
  - 用补丁版验证过（把补丁打在 `_checkouts/gun`，gun 的 hex 包没有 `src/gun.app.src`，要从
    `ebin/gun.app` 复制一份）：`bgc_conn_SUITE` 32 个全过；没有补丁时 `too_many_pings_idle` 跳过、其余照常。
    gun 上游支持后若选项名或消息格式不同，改 `bgc_subchannel` 的探测和 `gun_notify` 那一条即可。
- gun 本地的并发上限（`{stream_error, too_many_streams, _}`）不重试，按 unavailable 结束。

**与 §2–§6 的出入**：

- 名字解析不是单独的进程：channel 在第一次有调用时用一个临时进程做解析（dns 可能阻塞），结果发回
  channel。重新解析的触发：用着的连接断了、对外进入 transient_failure；dns 受最小间隔（30 s）限制，
  另有定期刷新（30 min）；解析失败且还没有地址时按退避重试（已排的更早的定时器不会被推迟）。
  dns TXT 里的 service config（A2）当时不做，M12 补上（§12）。
- 地址：`{Host, Port}` 或 `{unix, Path}`（gun 的 `open_unix/2`；抽象地址以 NUL 开头）。
- 对外状态由策略模块给出（`bgc_lb:state/2`），pick_first 按 A62 有粘性 transient_failure，不是 §2
  写的简单聚合；round_robin 是简单聚合。
- channel 空闲：调用方在 `counters` 里记进行中的调用数和累计调用数，channel 每 `idle_timeout / 10`
  检查一次，实际在 `idle_timeout` 到 `1.1 × idle_timeout` 之间进入 idle。调用方进程在调用中途死掉时
  计数不会减（channel 就不会再空闲），可以接受。
- keepalive：gun 不暴露"上次收到数据的时间"，所以是"每 `time` 检查一次、有进行中的调用（或
  `permit_without_calls`）就 PING"，不是 A8 的"`time` 内没有收到数据才 PING"。`time` 下限 10 s
  （`min_time` 可调，只给测试用）。
- 重试（A6）：
  - 适用于四种调用；提交之前发出的消息缓存着（256 KiB），重试时在新的流上重放，关过发送方向的
    也补 END_STREAM；收到响应头或超过缓存上限即提交；
  - Trailers-Only 的失败、非 200 的 HTTP 响应、RST_STREAM、连接断开都按状态码走 retryPolicy；
  - 透明重试：GOAWAY 之后被拒、REFUSED_STREAM，以及选到的连接恰好已退出（`DOWN noproc`），
    一个调用最多 10 次；重试时绕开刚看到在关的连接（`bgc_channel:pick/4`）；
  - 退避：`random(0, cur)`，cur 从 initialBackoff 起每次乘 multiplier、封顶 maxBackoff；有 pushback 时
    等 pushback 毫秒，cur 回到 initialBackoff；
  - throttling：令牌按千分之一存在 `atomics`（channel 级），重试只在令牌 > maxTokens / 2 时允许；
    状态码在 retryableStatusCodes 里的失败尝试减 1，成功的调用加 tokenRatio；
  - `grpc-previous-rpc-attempts` 计入透明重试与 hedge 尝试。
- hedging（A6）：
  - 与 retryPolicy 互斥；`maxAttempts`（含第一次，2～5）、`hedgingDelay`（缺省 0）、
    `nonFatalStatusCodes`（缺省空表）；
  - 第一次立即发，之后每 `hedgingDelay` 发一条并行尝试；任一尝试收到响应头即提交并取消其余；
  - 非致命失败只结束该尝试，其它 hedge 继续；致命失败取消其余并返回错误；
  - 令牌不足（`retryThrottling`）时不再发新的 hedge；pushback 负数同样冻结 hedge，合法值改下一条的时间；
  - 尝试级状态（连接、gun 流、解帧缓冲、窗口欠账）按流引用存在 `atts` map；`wait` 每处理一条消息就把
    状态写回进程字典（`recv` 超时、`headers/2` 都只读进程字典）；
  - 发 hedge 不等连接：channel 不是 ready 时这次 hedge 记为失败（计入 maxAttempts），到点再发下一条；
    透明重试换掉某条 hedge 时选不到连接，只结束这一条；
  - 限制：hedge 定时器发到调用方进程，只有调用方在 `recv` / `recv_all` / `headers` 里等待时才会发出
    新的 hedge（unary 不受影响；client streaming 只 `send` 不收时，hedge 推迟到开始收）。
- method config：`waitForReady` 被调用参数显式覆盖；`timeout` 与调用参数取早的；消息大小与 channel
  选项取小的。
- 新增 telemetry 事件 `[beamai_grpc, client, subchannel, state_change]`（`address`、`from`、`to`）。

**测试中发现并修掉的竞态**：

- 选到的连接恰好已退出时 `monitor` 立刻 `DOWN noproc`：请求没离开本机，改为透明重试；
- 进入 transient_failure 时的重新解析会把解析失败的短退避定时器换成 30 s 的最小间隔定时器；
- 上面说的 GOAWAY 与 `gun_down` 的先后。

## 11. M11 评估：精确的发送背压（2026-12-03）

现状（§9）：每交给 gun `send_buffer` 字节用 `gun:stream_info/2` 同步一次，只保证 gun 的邮箱不堆积；对端不读时
数据在 `cow_http2_machine` 的发送队列里排队，没有上限。

| 候选 | 结论 |
|---|---|
| gun `event_handler` 统计 DATA 帧 | **不可行**。gun_event 没有“DATA 已写出 socket”的事件（只有 `request_start` / `request_headers` / `request_end` 等，`request_end` 在带 fin 的数据交给 machine 时就触发，不管是否排队）；event handler 在 gun 进程里运行，拿到的也只是“交给 gun”的时刻。 |
| gun 补丁：`stream_info` 带上 `cow_http2_machine:get_stream_local_buffer_size/2` | 可行，改动约 10 行（`gun_http2:stream_info/2` 加一个键）。`bgc_call` 的同步点据此判断：本地缓冲超过阈值就等 `{gun_data, ...}`/重查，不再只看邮箱。与 `notify_goaway` 一样按运行时探测自动启用。 |
| gun 补丁：缓冲降到阈值以下时通知 owner | 最精确，但改动大（要在 gun_http2 的发送路径里加水位判断与消息），不建议。 |
| 不改：保持近似 | 当前行为：调用方最多比对端多推 `send_buffer` 加 HTTP/2 窗口（缺省 64 KiB，连接级由对端决定）之外的、在 machine 队列里的数据。服务端不读时这部分会增长。 |

决定（原）：与 GOAWAY 通知同样等上游。**2026-12-04 改为在 fork TTalkPro/gun 里打补丁**
（`patches/gun-stream-info-local-buffer-size.patch`，与 `notify_goaway` 同处）：

- gun：`gun:stream_info/2` 对 HTTP/2 流多返回 `local_buffer_size`（`cow_http2_machine:get_stream_local_buffer_size/2`，
  因流控排在 gun 里、还没写出 socket 的请求体字节数）；
- `bgc_call`：每 `send_buffer` 字节的同步点上，`local_buffer_size` 超过 `send_buffer` 就等（每 1～10 ms 重查）。
  等的时候照常处理到来的消息（与 `recv` 同一套 `wait/3`）：别的 hedge 的响应能提交、hedge 定时器和 deadline 照常触发、
  流结束就结束调用，调用结束或这次尝试没了就不再等，之后的 `send` 直接报错。一条流在 gun 里最多积压约 2 × `send_buffer`；
- 与 grpc-go 一样，被对端流控挡住的 `send` 会一直等（没有 deadline 时可能永远）：双向流里先发完再读、服务端逐条回显，
  发送量超过两边的窗口就会互相等。这是有界缓冲的代价，用 deadline 或边发边读避免；
- 不给这个键的 gun 只做邮箱同步（原来的近似），不用探测；
- 测试：`bgc_SUITE` 的 `send_backpressure`（handler 睡 1 s、扣着窗口，40 × 64 KiB 的发送等了约 1 s）、
  `send_backpressure_deadline`（等的时候 deadline 到，之后的 send 报 deadline_exceeded）；gun 没有这个键时跳过。

## 12. M12：DNS TXT 里的 service config（gRFC A2，2026-12-04）

- 开关：channel 选项 `dns_service_config`，缺省 `false`（与 grpc-java 一致；打开后每次解析多一次 DNS 查询）。
  只对 dns target 有效。
- 查询：每次解析（首次、重新解析、定期刷新）另查 `_grpc_config.<host>` 的 TXT 记录。一条记录的多个字符串按顺序
  拼起来；只看以 `grpc_config=` 开头的记录，有多条时整份不合法。值是 choice 的 JSON 数组，取第一个匹配的：
  `clientLanguage` 缺省或包含 `erlang`（不分大小写）、`percentage` 缺省或随机数（1–100）不大于它、
  `clientHostname` 缺省或包含 `inet:gethostname/0`。choice 只能有这四个字段，`serviceConfig` 必填，任一 choice
  不合法则整份不合法（`bgc_service_config:from_txt/2`）。
- 生效（`bgc_channel`）：解析器给了合法配置就换上；查不到记录、没有匹配的 choice（或查询失败）退回
  `service_config` 选项给的缺省配置；不合法的记一条 warning、沿用当前配置。换配置时调用配置（method config、
  重试 / hedging、限流）随 `persistent_term` 一起发布，限流参数没变时沿用原来的令牌桶；负载均衡策略变了就
  重建 LB 状态，现有 subchannel 交给新策略。round_robin 换成 pick_first 时多余的连接不主动断开，等它们断开
  或 channel 空闲时清掉。
- 解析器 behaviour 的 `resolve/2` 可以返回 `{ok, Addrs, #{service_config => ...}}`（`bgc_resolver`），自定义
  解析器也能提供 service config。
- 顺带：dns target 支持 authority（`dns://10.0.0.53/host:port`、`dns://[::1]:5353/host:port`），直接问这个 DNS
  服务器（`inet_res`，A / AAAA / TXT），不读 /etc/hosts；authority 只能是 IP 字面量。
- 与规范的出入：A2 要求查询失败时沿用上一次的配置，这里查询失败与“没有记录”不区分（`inet_res:lookup/4` 不给
  错误原因），都退回缺省配置。
- 验收：`bgc_SUITE` 的 `dns` 组 4 例（用 `bgc_fake_dns`：authority 解析、缺省不查 TXT、TXT 选中 choice、
  定期刷新时 TXT 变化 / 不合法 / 消失）；`bgc_tests` 16 例覆盖 choice 选择与校验。
