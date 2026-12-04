# beamai_grpc_client

[English](README.en.md) | 中文

基于 gun 的 gRPC 客户端：channel、名字解析、负载均衡、退避、keepalive、重试与 hedging。

设计：[grpc-client.md](../../designs/grpc-client.md)

```erlang
{ok, _} = beamai_grpc_client:start_channel(greeter, "localhost:50051", #{}),
{ok, Resp, _Md} = helloworld_greeter_client:say_hello(greeter, #{name => <<"x">>}, #{timeout => 1000}),

{ok, S} = routeguide_route_guide_client:list_features(rg, Rect, #{timeout => 5000}),
{ok, Features, _Trailers} = bgc:recv_all(S, 5000).
```

channel 选项见 `beamai_grpc_client` 的 moduledoc，调用选项与流 API 见 `bgc`。完整示例：
[examples/route_guide](../../examples/route_guide)；从 grpcbox 迁移：[docs/grpcbox-migration.md](../../docs/grpcbox-migration.md)。没有缺省超时：
不给 `timeout` / `deadline` 的调用会一直等。

重试 / hedging 按 service config（gRFC A6）配置：

```erlang
SC = #{<<"methodConfig">> => [#{<<"name">> => [#{<<"service">> => <<"helloworld.Greeter">>}],
                                <<"retryPolicy">> => #{<<"maxAttempts">> => 3,
                                                       <<"initialBackoff">> => <<"0.1s">>,
                                                       <<"maxBackoff">> => <<"1s">>,
                                                       <<"backoffMultiplier">> => 2,
                                                       <<"retryableStatusCodes">> => [<<"UNAVAILABLE">>]}}]},
{ok, _} = beamai_grpc_client:start_channel(greeter, "dns:///greeter.internal:50051",
                                           #{service_config => SC, lb_policy => round_robin}).
```

- 负载均衡：`pick_first`（缺省）、`round_robin`、`weighted_round_robin`（按后端的 ORCA 负载报告加权，gRFC A58，
  [orca.md](../../designs/orca.md)），或实现 `bgc_lb` 自定义；service config 的 `loadBalancingConfig` 优先。
- service config 可以来自 channel 选项、名字解析器，或 DNS TXT 记录（`dns_service_config => true`，gRFC A2）。
- 背压：接收方向按 `recv_window` 限制；发送方向每条流在 gun 里最多积压约 2 × `send_buffer`，被对端流控挡住时
  `send` 会等（与 grpc-go 一样，没有 deadline 时可能一直等）。
- keepalive（gRFC A8）：收到 GOAWAY too_many_pings 时间隔翻倍，空闲连接上也能发现（依赖 gun fork 的
  `notify_goaway`，见根目录 README）。
- 可观测性：`binary_log`（gRFC A16，[binlog.md](../../designs/binlog.md)）、channelz（[channelz.md](../../designs/channelz.md)）、
  telemetry 事件（`bg_telemetry`）；`bgc_orca:load_report/1` 从 trailers 取服务端的负载报告。
