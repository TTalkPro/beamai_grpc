# beamai_grpc_client

English | [中文](README.md)

gRPC client built on gun: channels, name resolution, load balancing, backoff, keepalive, retries and hedging.

Design (Chinese): [grpc-client.md](../../designs/grpc-client.md)

```erlang
{ok, _} = beamai_grpc_client:start_channel(greeter, "localhost:50051", #{}),
{ok, Resp, _Md} = helloworld_greeter_client:say_hello(greeter, #{name => <<"x">>}, #{timeout => 1000}),

{ok, S} = routeguide_route_guide_client:list_features(rg, Rect, #{timeout => 5000}),
{ok, Features, _Trailers} = bgc:recv_all(S, 5000).
```

Channel options are documented in the `beamai_grpc_client` moduledoc; call options and the stream API in `bgc`.
Full example: [examples/route_guide](../../examples/route_guide); migrating from grpcbox:
[docs/grpcbox-migration.en.md](../../docs/grpcbox-migration.en.md). There is no default timeout: a call without
`timeout` / `deadline` waits forever.

Retries and hedging are configured through the service config (gRFC A6):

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

- Load balancing: `pick_first` (default), `round_robin`, `weighted_round_robin` (weights from the backends' ORCA load
  reports, gRFC A58, [orca.md](../../designs/orca.md)), or your own `bgc_lb` module. `loadBalancingConfig` in the
  service config takes precedence.
- The service config can come from a channel option, from the name resolver, or from DNS TXT records
  (`dns_service_config => true`, gRFC A2).
- Backpressure: receiving is bounded by `recv_window`. When sending, each stream holds at most about
  2 × `send_buffer` bytes inside gun; when the peer's flow control blocks, `send` waits (as in grpc-go, without a
  deadline it may wait forever).
- Keepalive (gRFC A8): the interval doubles on GOAWAY too_many_pings, detected on idle connections too (needs the
  gun fork's `notify_goaway`, see the top-level README).
- Observability: `binary_log` (gRFC A16, [binlog.md](../../designs/binlog.md)), channelz
  ([channelz.md](../../designs/channelz.md)), telemetry events (`bg_telemetry`). `bgc_orca:load_report/1` extracts
  the server's load report from the trailers.
