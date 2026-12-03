# beamai_grpc_client

基于 gun 的 gRPC 客户端：channel、负载均衡、退避、keepalive、重试。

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

重试按 service config（gRFC A6）配置：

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

已知限制：gun 2.8.0 不把 GOAWAY 告诉连接的 owner，too_many_pings 只能在有流被 GOAWAY 取消时发现。
gun 支持 `notify_goaway`（补丁见 `patches/gun-2.8.0-notify-goaway.patch`，等上游）后自动启用
（designs/grpc-client.md §10）。
