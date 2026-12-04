# 从 grpcbox 迁移

[English](grpcbox-migration.en.md) | 中文

grpcbox（Apache-2.0）是 beamai_grpc 的参考实现之一。两者都把消息表示成 map，迁移主要是改配置、
回调签名和流 API。下面按 grpcbox（master 8a8de03）的写法对照；完整的四种调用示例见
[examples/route_guide](../examples/route_guide)（与 grpcbox 测试里的 route_guide 是同一个 proto）。

## 代码生成

| grpcbox | beamai_grpc |
|---|---|
| `rebar3_grpc_gen` 插件 + gpb（`{grpc, [{protos, ...}, {gpb_opts, ...}]}`） | `rebar3_beamai_grpc` 插件，自带编译器，不依赖 gpb（`{beamai_protoc, [{protos, ["proto"]}, {grpc, [{server, true}, {client, true}]}]}`） |
| `rebar3 grpc gen` 生成后提交进仓库 | `provider_hooks` 里挂 `{pre, [{compile, {protobuf, compile}}]}`，每次 compile 增量生成，生成物不进仓库 |
| `<pkg>_<svc>_bhvr`、`<pkg>_<svc>_client`、`<proto>_pb` | 同名（`<pkg>_<svc>_bhvr` / `_client` / `<proto>_pb`） |
| gpb 选项决定字符串是 list 还是 binary | 字符串与 bytes 一律 binary；枚举是原子；oneof 是 `{Field, Value}`；map 字段是 map |

gpb 的 `maps` + `strings_as_binaries` 生成的消息可以原样用；用了 list 字符串的代码要改成 binary。

## 服务端

### 启动

grpcbox 在 `sys.config` 里配 `servers`，应用启动时一起起：

```erlang
{grpcbox, [{servers, [#{grpc_opts => #{service_protos => [route_guide_pb],
                                       services => #{'routeguide.RouteGuide' => routeguide_route_guide}},
                       listen_opts => #{port => 8080}}]}]}
```

beamai_grpc 由调用方起，或者用 `child_spec/2` 挂进自己的监督树。服务实现模块自己声明 behaviour，
不用再列 `service_protos`：

```erlang
{ok, _} = beamai_grpc_server:start(route_guide, #{port => 8080, services => [rg_server],
                                                   health => true, reflection => true}).
%% 或
Children = [beamai_grpc_server:child_spec(route_guide, #{port => 8080, services => [rg_server]})].
```

| grpcbox | beamai_grpc |
|---|---|
| `listen_opts => #{port, ip}` | `port`、`ip`（`{local, Path}` 是 unix socket） |
| `transport_opts => #{ssl => true, certfile, ...}` | `transport => tls, tls_opts => [...]` |
| `server_opts`（HTTP/2 设置） | `max_concurrent_streams`；其余放 `http2_opts`，原样交给 cowboy |
| `pool_opts => #{size}`（acceptor 池） | 用 ranch 缺省；连接与流的进程模型由 cowboy 决定 |
| `grpc_opts => #{unary_interceptor, stream_interceptor}` | `unary_interceptors` / `stream_interceptors`（列表，第一个在最外层） |
| `grpcbox_health_service`、`grpcbox_reflection_service` 写进 `services` | `health => true`、`reflection => true`（反射同时有 v1 与 v1alpha） |
| `grpcbox_health:...` 改状态 | `beamai_grpc_health:set_status(Server, Service, serving \| not_serving)` |

### 回调

| | grpcbox | beamai_grpc |
|---|---|---|
| unary | `f(Ctx, Req) -> {ok, Resp, Ctx}` | `f(Req, Ctx) -> {ok, Resp, Ctx}`（**参数顺序相反**） |
| server streaming | `f(Req, Stream) -> ok`，`grpcbox_stream:send(Msg, Stream)` | `f(Req, Stream) -> ok`，`bgs_stream_ref:send(Stream, Msg)`（**参数顺序相反**，返回 `ok \| {error, _}`） |
| client streaming | `f(Ref, Stream)`，`receive {Ref, Msg}` / `{Ref, eos}`，返回 `{ok, Resp, Stream}` | `f(Stream)`，`bgs_stream_ref:recv(Stream)` 返回 `{ok, Msg, Stream1} \| eos \| {error, _}`，返回 `{ok, Resp, Stream}` |
| bidi | `f(Ref, Stream)`，同上收消息，`grpcbox_stream:send/2` 发 | `f(Stream)`，`recv/1` 收、`send/2` 发 |
| 响应头 | `grpcbox_stream:add_headers(Hs, Stream)` | `bgs_ctx:set_headers(Ctx, Md)` / `bgs_stream_ref:send_headers(Stream, Md)` |
| trailers | `grpcbox_stream:add_trailers(Ts, Stream)` | `bgs_ctx:set_trailers(Ctx, Md)` / `bgs_stream_ref:set_trailers(Stream, Md)` |
| 请求 metadata | `ctx:get(Ctx, ...)`、`grpcbox_metadata` | `bgs_ctx:metadata(Ctx)`（流里用 `bgs_ctx:metadata(bgs_stream_ref:ctx(S))`） |
| deadline | `ctx:deadline(Ctx)` | `bgs_ctx:deadline/1`、`bgs_ctx:remaining/1` |

收消息方式的差别最大：grpcbox 把请求消息推到 handler 的邮箱，beamai_grpc 是拉模式（`recv`），
由此做接收背压，handler 不取消息时连接不再补窗口。把 `receive {Ref, ...}` 循环改成 `recv` 循环即可，
见 `examples/route_guide/src/rg_server.erl` 的 `record_route/1`、`route_chat/1`。

### 错误

| grpcbox | beamai_grpc |
|---|---|
| `{grpc_error, {Status, Message}}`（Status 是 `<<"5">>` 这样的二进制，`?GRPC_STATUS_NOT_FOUND`） | `{error, bg_error:new(not_found, Message)}`，状态码是原子 |
| `throw(?GRPC_ERROR(...))` / `exit(...)` | `bg_error:raise(Status, Message)`（即 `throw({grpc_error, E})`） |
| `{grpc_extended_error, #{status, message, trailers}}` | `bg_error:new(Status, Msg, Details)`（`google.rpc.Status` 的 details，见 `bg_error`）；附加 trailers 用 `bgs_ctx:set_trailers/2` |

未捕获的异常都以 `unknown` 结束，不把异常内容发给客户端。

## 客户端

| grpcbox | beamai_grpc |
|---|---|
| `sys.config` 里 `client => #{channels => [{Name, [{http, Host, Port, []}], Opts}]}` | `beamai_grpc_client:start_channel(Name, Target, Opts)`；Target 是 `{Host, Port}` 或 `dns:///host:port` 等 URI |
| `Mod:get_feature(Ctx, Req, #{channel => Name})` | `Mod:get_feature(Name, Req, #{timeout => Ms})` |
| 返回 `{ok, Resp, #{headers, trailers}}` | 同形 |
| 流：`grpcbox_client:send/2`、`close_send/1`、`recv_data/2`、`recv_trailers/1` | `bgc:send/2`、`bgc:close_send/1`、`bgc:recv/2`、`bgc:recv_all/2`、`bgc:trailers/1` |
| `balancer => round_robin \| random \| hash \| direct` | `lb_policy => pick_first \| round_robin \| weighted_round_robin`，或 service config 的 `loadBalancingConfig`；自定义策略实现 `bgc_lb` |
| 无 | 重试与 hedging（gRFC A6）、keepalive（A8）、名字解析与定期刷新、DNS TXT 里的 service config（A2）、channel 空闲、精确的发送背压 |

客户端没有缺省超时：不给 `timeout` / `deadline` 的调用会一直等（与 grpc-go 一致）。

## 其他差别

- 服务端缺省不压缩响应（`compression => []`）；请求方向接受所有已注册算法。grpcbox 按配置压缩。
- 服务端对 HTTP/2 帧速率的防洪上限比 cowboy 缺省值宽（见 `beamai_grpc_server` 的 moduledoc），
  高并发 unary 不会被 GOAWAY ENHANCE_YOUR_CALM 断开；需要更紧时用 `http2_opts` 覆盖。
- 统计用 `telemetry` 事件（见 `bg_telemetry`），没有 grpcbox 的 `stats_handler` / OpenCensus 接口；另有 binary logging（`binary_log`）
  与 channelz（服务端选项 `channelz => true`）。
