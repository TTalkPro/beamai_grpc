# beamai_grpc_server

基于 cowboy 的 gRPC 服务端（内置 health 与 reflection 在 M11）。

设计：[grpc-server.md](../../designs/grpc-server.md)

```erlang
{ok, _} = beamai_grpc_server:start(my_server, #{port => 50051, services => [greeter_impl]}).
```

`greeter_impl` 实现 `rebar3 protobuf compile` 生成的 `<pkg>_<svc>_bhvr`。选项见 `beamai_grpc_server` 的 moduledoc。

与 grpc-go 的差异：keepalive 只支持 `max_connection_idle`；不做服务端主动 PING、ping strike、
`MAX_CONNECTION_AGE`（见设计 §7）。
