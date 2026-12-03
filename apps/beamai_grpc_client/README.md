# beamai_grpc_client

基于 gun 的 gRPC 客户端：channel、负载均衡、退避、keepalive、重试（M9 已有：静态地址、pick_first、退避、四种调用；其余在 M10）。

设计：[grpc-client.md](../../designs/grpc-client.md)

```erlang
{ok, _} = beamai_grpc_client:start_channel(greeter, "localhost:50051", #{}),
{ok, Resp, _Md} = helloworld_greeter_client:say_hello(greeter, #{name => <<"x">>}, #{timeout => 1000}),

{ok, S} = route_guide_client:list_features(greeter, Rect),
{ok, Features, _Trailers} = bgc:recv_all(S, 5000).
```

channel 选项见 `beamai_grpc_client` 的 moduledoc，调用选项与流 API 见 `bgc`。没有缺省超时：
不给 `timeout` / `deadline` 的调用会一直等。
