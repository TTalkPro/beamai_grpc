# beamai_grpc_server：gRPC 服务端设计（cowboy）

状态：草案（2026-12-02）
上级：[00-overview.md](00-overview.md)，公共部分见 [grpc-common.md](grpc-common.md)

## 1. 架构

```
cowboy listener (ranch)  ── protocols => [http2]
  └─ cowboy_http2 连接进程（每连接一个）
       └─ bgs_stream（自定义 cowboy_stream 处理器，跑在连接进程里，每个流一个状态）
            └─ handler 进程（每个 RPC 一个，spawn 出来；运行用户 callback）
```

- **为什么不用普通 cowboy handler**：要拿到原始 DATA 字节自己拆帧，要用 `{flow, N}` 自己补接收窗口（做背压），要在 RST_STREAM 时拿到 `terminate/3` 回调去取消 handler。`cowboy_stream` 这几样都能做到，普通 handler 只能用 `read_body`。
- `bgs_stream` 运行在**连接进程**里，必须轻量：只做拆帧、解码调度、发命令。耗时的反序列化和用户逻辑都放在 handler 进程。消息解码在 handler 进程里做，连接进程只负责拆帧。
- handler 进程用 `{spawn, Pid, Shutdown}` 命令登记给 cowboy，由 cowboy 负责在流结束时清理（关闭超时缺省 5 s，可配置）。

## 2. 启动与配置

```erlang
beamai_grpc_server:start(Name, #{
    transport => tcp | tls,
    port => 50051, ip => any,
    tls_opts => [...],                        % tls 时必填；ALPN 由 cowboy 自动设为 h2
    services => #{<<"helloworld.Greeter">> => #{module => greeter_impl,
                                                 pb => helloworld_pb}},
    %% 或简写：services => [greeter_impl]，模块需导出 '$grpc_service'/0（生成的 bhvr 提供）
    unary_interceptors => [...], stream_interceptors => [...],
    max_recv_message_size => 4194304, max_send_message_size => infinity,
    compression => [<<"gzip">>, <<"deflate">>],
    max_concurrent_streams => 100,
    keepalive => #{min_recv_ping_interval_without_data => 300000, ...},   % 见 §7
    http2_opts => #{...},                     % 透传给 cowboy，如窗口大小
    health => true, reflection => true,       % 自动注册内置服务
    auth => fun((Peer, Headers) -> ok | {error, grpc_error()})
}) -> {ok, pid()}.

beamai_grpc_server:stop(Name) -> ok.          % 优雅停机，见 §8
beamai_grpc_server:child_spec(Name, Opts).    % 嵌进宿主自己的监督树
```

- 服务注册表在启动时建好，放进 `persistent_term`，键为 `{bgs, Name}`，值为 `#{Path => MethodEntry}`。按 `:path` 的二进制直接查，不用原子。
- `MethodEntry` 包含 callback 模块、函数名（`erlang_name`）、输入输出类型、流标志、编解码模块、单方法覆盖的上限。
- 生成的 bhvr 里列出的方法，实现模块没导出的：启动时打警告，调用时回 `unimplemented`。

## 3. 请求处理流程

1. `init/3`：
   - 校验 `:method` 必须是 POST，否则回 HTTP 405。
   - 校验 `content-type` 是 `application/grpc` 或 `application/grpc+xxx`，否则回 HTTP 415；`+xxx` 要有已注册的编解码器，否则回 unimplemented。
   - 校验 `te: trailers`。缺失时 cowboy 发不出 trailers，所以回 HTTP 400 加 Trailers-Only，状态为 internal。
   - 查路径，查不到就用 Trailers-Only 回 unimplemented。
   - 解析 `grpc-timeout`，算出 deadline；解析 `grpc-encoding`，不支持的算法回 unimplemented。
   - 调用 `auth`。
   - 解析 metadata，`-bin` 值做 base64 解码。
   - spawn handler 进程，启动 deadline 定时器。
2. `data/4`：
   - 用 `bg_frame` 拆帧，把完整消息转发给 handler（消息体尚未解码）。
   - 背压：handler 侧每消费一条消息就 ack 一次；`bgs_stream` 在已转发未消费的数据超过阈值（缺省 1 MiB）之前，持续用 `{flow, N}` 补窗口，超过就停止补，让 HTTP/2 流控把发送方顶住。
   - END_STREAM 时通知 handler：`eos`。
3. `info/3`：处理 handler 发来的消息，转成 cowboy 命令：
   - `{send_headers, Md}` → `{headers, 200, H}`，只能发一次；第一条消息发出前如果还没发过，自动补发。
   - `{send_msg, Bin, Opts}` → `{data, nofin, Frame}`；Bin 已经在 handler 进程里编码好，并按需压缩。
   - `{finish, Status, Md}`：如果已经发过 headers，发 `{trailers, T}`；否则合成 Trailers-Only（`{response, 200, H, <<>>}`）。
   - cowboy 的 `{alarm, stream_buffer_full | connection_buffer_full, on | off}` 用来实现发送方向的背压，做法与 `cowboy_stream_h` 相同：告警打开时暂停对 handler 的 send ack。
     - 风险：这个告警事件 cowboy 没有写进文档，见 §10。
   - deadline 定时器到期：杀掉 handler（退出原因 `{shutdown, deadline_exceeded}`），回 deadline_exceeded。
4. `terminate/3`（含客户端 RST_STREAM、连接断开）：如果 handler 还活着，发 `{grpc_cancel, Reason}` 并 `exit(Pid, {shutdown, cancelled})`，同时清理定时器。

## 4. 用户 callback（生成的 bhvr）

```erlang
%% unary
-callback say_hello(Req :: map(), Ctx :: bgs_ctx:t()) ->
    {ok, Resp :: map(), Ctx :: bgs_ctx:t()} | {ok, Resp :: map()} | {error, grpc_error()}.

%% server streaming
-callback list_features(Req :: map(), Stream :: bgs_stream_ref:t()) ->
    ok | {error, grpc_error()}.

%% client streaming
-callback record_route(Stream :: bgs_stream_ref:t()) ->
    {ok, Resp :: map(), bgs_stream_ref:t()} | {error, grpc_error()}.

%% bidi
-callback route_chat(Stream :: bgs_stream_ref:t()) ->
    ok | {error, grpc_error()}.
```

流句柄 API（在 handler 进程里调用）：

```erlang
bgs_stream_ref:recv(Stream [, Timeout]) -> {ok, Msg, Stream} | eos | {error, cancelled | deadline_exceeded}.
bgs_stream_ref:send(Stream, Msg [, Opts]) -> ok | {error, cancelled}.   % 阻塞直到 ack，带背压
bgs_stream_ref:send_headers(Stream, Md) -> ok.
bgs_stream_ref:set_trailers(Stream, Md) -> Stream.
bgs_stream_ref:ctx(Stream) -> bgs_ctx:t().
```

- 与 grpcbox 的区别：
  - client-streaming 和 bidi 改为**拉模式**（`recv`），不再往邮箱里推 `{Ref, Msg}`；拉模式可以自然地形成背压。
  - 流句柄是一个不可变 map，只在 handler 进程内部有效，不跨进程传递。
- `bgs_ctx`：取 deadline、剩余时间、peer（ip、port、TLS 证书）、请求 metadata、方法信息；设置响应头 / trailers metadata；`cancelled/1` 用来检查是否已被取消（非阻塞）。
- **错误**：
  - callback 返回 `{error, #{status, message, details, trailers}}`，或者 `throw({grpc_error, Err})`，按指定状态结束。
  - 其它崩溃回 `unknown`，message 只写"internal error"，不把崩溃原因泄露给客户端；同时写一条 logger 日志并发 telemetry exception 事件。
  - 用户代码可以返回任意状态码。statuscodes.md 里"库不应生成"的清单只约束本库自己产生的错误。

## 5. 编解码与压缩

- 解码在 handler 进程里做，用 `MethodEntry` 里的编解码器（缺省是生成模块的 `decode_msg/2`）。
- 回包压缩算法：从请求的 `grpc-accept-encoding` 和服务端支持的算法取交集。服务端偏好由 `compression` 列表的顺序决定；可以用 `bgs_ctx:set_compression/2` 逐 RPC 覆盖。
- 响应头带 `grpc-accept-encoding`。

## 6. 拦截器

- unary：`fun(Req, Ctx, Info, Next)`。Next 就是调用用户 callback。
- 流：`fun(Stream, Ctx, Info, Next)`。拦截器可以给 Stream 包上 `#{on_send => F, on_recv => G}`，`bgs_stream_ref:send/recv` 会依次调用这些钩子。这样就能看到每条消息，修正了 grpcbox 里 `create_send_fun` 的 bug。
- 链的执行顺序：配置列表里第一个拦截器在最外层。

## 7. keepalive / 连接管理

cowboy 有的：自动回 PING ACK、`idle_timeout`、`inactivity_timeout`、`max_received_frame_rate`、`max_cancel_stream_rate`、优雅 GOAWAY。

cowboy 没有的：服务端主动 PING、ping strike（客户端 PING 太频繁时回 GOAWAY ENHANCE_YOUR_CALM）、MAX_CONNECTION_AGE / MAX_CONNECTION_IDLE。

方案：
1. **第一版**：把 `keepalive.min_recv_ping_interval_without_data` 映射到 cowboy 的 `max_received_frame_rate`，做粗略的保护；`max_connection_idle` 映射到 `idle_timeout`。在 README 里写明与 grpc-go 的差异。
2. **M11 之后**：评估给 cowboy 加一个 `cowboy_http2` 连接级钩子，或者实现自己的连接进程，来补齐 ping strike 和 MAX_CONNECTION_AGE。cowboy 的 `cowboy_http2` 是 `-behaviour` 之外的普通模块，不能直接扩展。先做个原型，再决定是提 PR 给上游还是自己维护 fork。评估结论见 §12。

## 8. 优雅停机

`stop/1`：
1. `ranch:suspend_listener`，不再接受新连接。
2. 对每个连接触发 cowboy 的 `initiate_closing`，发 GOAWAY（`goaway_initial_timeout` / `goaway_complete_timeout`）。
3. 等进行中的 RPC 结束；到了 `shutdown_timeout`（缺省 30 s）还没结束的，以 `unavailable` 结束。
4. `ranch:stop_listener`。

## 9. 内置服务

| 服务 | 要点 |
|---|---|
| `grpc.health.v1.Health` | `check` / `watch` / `list`（List 是较新的方法，以 grpc-proto 里的 health.proto 为准）。<br>状态表放在 ets，`beamai_grpc_health:set_status(Server, Service, serving \| not_serving \| service_unknown)` 修改，`watch` 订阅变化（每个 watch 流一个订阅，状态变化时推送）。<br>空服务名表示整个 server。停机时所有服务置为 NOT_SERVING。 |
| `grpc.reflection.v1.ServerReflection` 与 `v1alpha` | 双向流。四类请求都要实现：`file_by_filename`、`file_containing_symbol`、`file_containing_extension`、`all_extension_numbers_of_type`，以及 `list_services`。<br>数据来自 `bpb_descriptor`，只覆盖已注册服务的 proto 及其传递依赖。返回 file 时带上依赖链，或只返回请求的那个文件（可配置，grpc-go 返回整条依赖链）。 |
| `xds.service.orca.v3.OpenRcaService` | 服务端选项 `orca => #{recorder => Name, oob => true}`。ORCA 的 OOB 负载报告，见 designs/orca.md。 |
| `grpc.channelz.v1.Channelz` | 服务端选项 `channelz => true`。七个 unary RPC，数据来自节点级登记表 `bg_channelz`，见 designs/channelz.md。 |

## 10. 风险

| 项 | 处理 |
|---|---|
| cowboy 的 `{alarm, _, on/off}` 是内部事件 | 锁定 cowboy 版本；加回归测试（发送大量数据时确认 handler 被阻塞）；升级 cowboy 前先跑这个测试 |
| 请求方向的 trailers cowboy 不支持 | gRPC 不使用，忽略 |
| 服务端不能主动发 RST_STREAM CANCEL | 一律走 trailers，规范允许 |
| 连接进程里做拆帧 | 大消息拆帧只是拼二进制，开销可接受；解码移到 handler 进程，基准见 [bench-grpc.md](bench-grpc.md) |

## 11. M8 实现记录（2026-12-03）

**M8-01 原型结论**（cowboy 2.21.0 / cowlib 2.16）：

- `{flow, N}`：连接进程按"已请求未收到"的字节数维护窗口（`cow_http2_machine:ensure_window`）。`bgs_stream`
  在 `init/3` 先给 1 MiB，之后每收一段 DATA 补回同样多；已转发给 handler、handler 还没取走的字节超过
  1 MiB 时扣住不补，等 handler 的 ack。实测 handler 1 s 不取消息时邮箱里 32/160 条（每条 64 KiB），
  之后全部收到。半条消息留在拆帧缓冲里的字节照常补窗口，否则超过窗口的大消息会卡死。
- `{alarm, stream_buffer_full | connection_buffer_full, on | off}`：在发送缓冲超过 `max_stream_buffer_size` /
  `max_connection_buffer_size` 时发给流处理器，做法照 `cowboy_stream_h`（告警期间不给 handler 发送确认）。
  实测客户端不读时 handler 只交出 17/200 条。`bgs_SUITE:send_backpressure` 是升级 cowboy 前要跑的回归测试。
- Trailers-Only：`{response, 200, Headers, <<>>}` 发成一个带 END_STREAM 的 HEADERS。
- 结束流用 `stop`：trailers 还在队列里时 cowboy 等它发完；请求方向还没结束时回 RST_STREAM NO_ERROR。
- 客户端 RST_STREAM：cowboy 调 `terminate/3`，随后 `cowboy_children:shutdown` 结束 handler。
- `te`：h2 下 cowboy 发 trailers 并不看请求的 `te`（§3 原来的理由不成立）。仍按 §3 拒绝缺 `te: trailers`
  的请求（HTTP 400 + Trailers-Only internal），与 grpc-java 一致，也能尽早发现不兼容的代理。
- cowboy 的头是 map：重复键按规范允许的方式用 `, ` 合并（`-bin` 的接收方按逗号拆分）；响应头的顺序由
  cowboy 决定（伪头在前）。

**与 §2–§7 的出入**：

- 注册表放在 cowboy 的协议选项里随连接走，不用 `persistent_term`；`child_spec/2` 因此没有副作用。
- unary：handler 把响应头、消息、trailers 一次交给连接进程，不等发送确认。
- 取消：连接进程先给 handler 发 `{bgs, Ref, cancel}` 再 `exit(Pid, {shutdown, cancelled})`；不 trap_exit
  的 handler 立刻结束，`bgs_ctx:cancelled/1` 只对 trap_exit 的 handler 有意义。deadline 到期直接 `kill`。
- 接收窗口（1 MiB）与已转发未取上限（1 MiB）M8 时是常量；消息大小上限只有 server 级。M12 补上：
  选项 `max_recv_window` / `max_pending`，消息大小上限可以给一张表（按方法 `:path` 或服务名覆盖）。
- `compression` 缺省 `[]`：不主动压缩响应（与 grpc-go 一致）；请求方向接受所有已注册算法。
- keepalive 只映射了 `max_connection_idle`（见 tasks/M8 结果）；`idle_timeout` / `inactivity_timeout` 缺省不限。
- 优雅停机：`ranch:suspend_listener` + `ranch:stop_listener`；连接的 `shutdown`（ranch）与 cowboy 的
  `goaway_complete_timeout` 都设成 `shutdown_timeout`。到时仍未结束的连接被关闭，客户端看到 `unavailable`。
- 内置服务（§9）在 M11，见 §12。

## 12. M11 实现记录（2026-12-03）

**内置服务（§9）**：

- `health => true` / `reflection => true`，缺省都关。内置服务和用户服务一样走注册表，`list_services` 里也有它们。
  proto 取自 grpc-proto（`beamai_protobuf/priv/proto/grpc/`，附 `LICENSE-grpc-proto`），由 `scripts/bootstrap.sh`
  生成进 `beamai_grpc_server/src`（`grpc_health_v1_health_pb` 等），不要手改。
- health 的状态表是 `beamai_grpc_health` 拥有的 ets（这个 gen_server 在 `beamai_grpc_server` 应用的监督树里），
  Watch 订阅用 monitor 清理。`stop/1` 先置 NOT_SERVING 并让 Watch 流以 `unavailable` 结束，再停监听，
  不拖住优雅停机；`child_spec/2` 起监听后再设初始状态（包了一层 `start_listener/3`）。
- reflection 的数据来自 `bpb_descriptor`，覆盖已加载的全部生成模块，不只本 server 的服务。返回文件时请求的
  文件在前且总是发，同一个流上发过的依赖不再发（与 grpc-go 一致）。依赖是否一起发可配：
  服务端选项 `reflection => #{deps => all | none}`（`none` 只回请求的文件），缺省 `all`。
- 验收：`bgs_builtin_SUITE`（13 例）；`scripts/check-grpcurl.sh` 用 grpcurl v1.9.3（docker）跑 list、describe、
  JSON 调用、health Check。

**其他改动**：

- `bg_codec:pb_for/2`：消息类型不在服务所在的 pb 模块里（import 进来的类型）时按 `bpb_registry` 找，结果缓存在
  `persistent_term`。原来回 `unknown_message`。
- 拆帧带出压缩标志（`bg_frame` 选项 `flags`），handler 可以用 `bgs_ctx:request_compressed/1`、
  `bgs_stream_ref:last_compressed/1` 查（interop 的 `expect_compressed` 要用）。
- 防洪缺省值：cowboy 的 `max_received_frame_rate`（每 10 s 10000 帧）、`max_reset_stream_rate`、
  `max_cancel_stream_rate` 在每秒几千次 unary 时就会触发，回 GOAWAY ENHANCE_YOUR_CALM 把正常客户端踢掉。
  改成每秒 100000 帧、200 次 RST_STREAM、1000 次取消；`http2_opts` 可覆盖。
- 互通：`test/interop/run.sh self | go-client | go-server`，与 grpc-go v1.72.0 双向 48 项通过、6 项有理由跳过
  （grpc-go 的 interop client 没有 client_compressed_* 四个用例；grpc-go 的 server 不检查 `expect_compressed`）。

**§7 第 2 点评估（M11-06）**：

| 项 | 结论 |
|---|---|
| MAX_CONNECTION_AGE | **不需要改 cowboy**。`sys:terminate(ConnPid, Reason, T)` 让 cowboy 的连接进程走 `initiate_closing`，与停机时一样发 GOAWAY、等进行中的流结束（实测：GOAWAY 后已开的双向流照常收发，新调用走新连接，旧连接在流结束后退出）。实现：每个 server 一个进程，定期 `ranch:procs(Ref, connections)`，记下首次看到的时间，到期（加 ±10% 抖动）后在单独的进程里 `sys:terminate`；`MAX_CONNECTION_AGE_GRACE` 到期仍未退出就 `exit(Pid, kill)`。精度是扫描间隔（取 age 的 1/10，最少 1 s）。工作量小，排进 M12。 |
| MAX_CONNECTION_IDLE | 已有，映射到 cowboy 的 `idle_timeout`（M8）。 |
| 服务端主动 PING | cowboy 没有。死连接用 TCP keepalive（ranch `socket_opts` 里 `{keepalive, true}`）兜底；HTTP/2 层的 PING 要改 cowboy。 |
| ping strike（PING 太频繁回 ENHANCE_YOUR_CALM） | cowboy 在连接进程里直接回 PING ACK，没有回调，只能靠 `max_received_frame_rate` 粗略限制。精确实现要给 cowboy 加选项（例如按 PING 计数的速率上限），等于 fork cowboy。**仓主定（2026-12-04）：不做**——只是保护性的，不影响正确性与互通，不值得为它 fork cowboy。 |
| 自己写连接进程 | 不值得：要重做 cowboy_http2 的流量控制、设置协商、优雅关闭，只为了 ping strike。 |

**M12 补上的部分**：

- `MAX_CONNECTION_AGE` / `MAX_CONNECTION_AGE_GRACE`（选项 `max_connection_age` / `max_connection_age_grace`，
  毫秒）：模块 `bgs_conn_age`，每个 server 一个进程。定期 `ranch:procs/2` 扫描连接，第一次看到某个连接时
  记下时刻并算一个到期时刻（年龄 ± 10% 的抖动，同一批进来的连接不会同时到期）。到期后
  `sys:terminate/3` 让 cowboy 的连接进程走 `initiate_closing`：先发 GOAWAY，已经开着的流照常收发，
  流结束后连接才退出；宽限期到了连接还在就 `exit(Pid, kill)`。cowboy 自己在优雅关闭时还有
  `goaway_complete_timeout`，配了连接年龄时把它设成宽限期（`infinity` 即不限，否则取宽限期与
  `shutdown_timeout` 中大的那个），停机仍受 ranch 的 `shutdown`（= `shutdown_timeout`）约束。扫描间隔是年龄的
  1/10（最少 1 s），所以到期时刻的精度就是扫描间隔；宽限期用定时器精确到毫秒。`stop/1` 停掉这个进程；
  监听被 ranch 的监督树重启时它每 500 ms 再看一次，连续 5 s 不在才退出；`child_spec/2` 换了选项重启时，
  没有 `max_connection_age` 就停掉上一次留下的进程。
  验收：`bgs_SUITE` 的 `max_connection_age`（裸连接收到 GOAWAY，之后连接结束、监听照常服务）、
  `max_connection_age_grace`（宽限期到了连接被杀掉，handler 进程跟着死）、
  `max_connection_age_stream`（GOAWAY 之后已经开着的流照常跑完）。
- 接收窗口与已转发未取上限做成选项：`max_recv_window`（缺省 1 MiB）、`max_pending`（缺省 1 MiB）。
- 消息大小上限按方法覆盖：`max_recv_message_size` / `max_send_message_size` 给整数是全局上限；给一张表时
  先按方法路径（`:path`）找、再按服务名找，都没有就用表里的 `default`（没有则回缺省值）。

## 13. M12 grpc-web（2026-12-03）

- 实现在 `bgs_web`（帧 / content-type / base64 / CORS）和 `bgs_stream`（cowboy 中间层的分支）；server 选项
  `grpc_web` 缺省 `false`，`true` 或 `#{cors => Origin}` 打开。打开时 cowboy `protocols` 加 `http`，TLS ALPN
  加 `http/1.1`；HTTP/1.1 上只接受 grpc-web，原生 gRPC 仍只走 HTTP/2（否则 415）。
- 接受 `application/grpc-web` / `application/grpc-web+proto|+json` 与 `application/grpc-web-text` /
  `application/grpc-web-text+proto|+json`，content-type 参数和大小写忽略；grpc-web 不要求 `te: trailers`。
  `bgs_web:request_headers/2` 把请求头换成原生 gRPC 的 content-type，后续 timeout / metadata / 编解码复用
  原有解析。
- 二进制模式的响应帧格式和 gRPC 相同；trailers 不用 HTTP/2 trailers，而是响应体最后一个帧（首字节 `0x80`），
  帧载荷是 HTTP/1 头块。HTTP/1.1 上最后一帧用 `{data, fin, _}` 结束 chunked；HTTP/2 上这一帧带 END_STREAM。
  Trailers-Only 也是 HTTP 200 + 只有 trailers 帧，并设置 `content-length`。
- text 模式请求方向按 4 字符一组增量 base64 解码，容忍分组跨 TCP 段和分段 padding，不合法时调用以 `internal`
  结束；响应方向每个帧单独编码、各自补 padding（PROTOCOL-WEB.md 允许，Envoy 也这样），每条消息发出就能被
  浏览器解开。
- HTTP/1.1 上浏览器带的传输层头（`origin`、`referer`、`accept*`、`sec-*`、`x-grpc-web` 等）不进 metadata，
  也不算进请求头大小上限；`cookie`、`x-user-agent`、`authorization` 和自定义头照常进 metadata。
- 打开 grpc-web 后 h2c（prior knowledge）连接先经过 cowboy_http，它的 `request_timeout`（缺省 5 s）在客户端
  发 preface 之前生效：连上后 5 s 不发 preface 的客户端会被断开。需要时用 `http2_opts => #{request_timeout => ...}`
  调大。
- `OPTIONS` 只用来处理 CORS 预检，配置 `cors => Origin` 时回 204 和 `access-control-*`：`allow-headers` 原样回
  请求的 `access-control-request-headers`（自定义 metadata 也能过预检），没给时用缺省列表。所有响应（包括在
  init 里就拒绝的 Trailers-Only、415、405）都带 `access-control-allow-origin` 与 `expose-headers`
  （`grpc-status` / `grpc-message` / `grpc-status-details-bin` / `grpc-encoding` / `grpc-accept-encoding`）；
  响应 metadata 的名字事先不知道，浏览器读不到，这一点与 Envoy 的缺省行为相同。
- 验收：`bgs_web_SUITE` 14 例（binary / text unary、server stream、错误 Trailers-Only、unimplemented、HTTP/1.1
  原生拒绝、CORS 普通 / 预检、content-type 参数；text 模式的错误状态、逐帧编码的流、不合法 base64、拒绝时的
  CORS、预检回显请求头）；`bgs_web_tests` 覆盖 content-type、trailers 帧、base64 与请求头过滤。

**审查修复（2026-12-04）**：text 模式的 Trailers-Only 丢最后 1–2 字节、流式消息的尾巴拖到下一帧（改为逐帧编码）；
init 里拒绝的响应缺 CORS 头；不合法 base64 让流处理器崩溃；`max_connection_age_grace => infinity` 实际被
`goaway_complete_timeout`（= `shutdown_timeout`）截成约 31 s；连接年龄进程在监听重启时永久退出、换选项重启后残留；
reflection 的 `deps` 存在 `persistent_term` 里，`child_spec` 重启后残留（改为从监听的协议选项读）；
`max_connection_age` / `max_connection_age_grace` / `reflection` / `grpc_web` / `max_recv_window` / `max_pending`
写错时要到运行时才暴露（改为启动时报 `{bad_option, Key, Value}`）；`grpc-accept-encoding` 缓存与
`bg_compress:register/1` 并发时可能停在旧值（缓存带上算它时的算法表，不一致就重算）。
