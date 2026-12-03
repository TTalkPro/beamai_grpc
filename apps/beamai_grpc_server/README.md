# beamai_grpc_server

基于 cowboy 的 gRPC 服务端：四种调用、拉模式的流句柄（收发都有背压）、deadline、取消、压缩、拦截器、
auth、telemetry、优雅停机、TLS，内置 health 与 reflection。

设计：[grpc-server.md](../../designs/grpc-server.md)

```erlang
{ok, _} = beamai_grpc_server:start(my_server, #{port => 50051, services => [greeter_impl],
                                                 health => true, reflection => true}).
%% 挂进自己的监督树
beamai_grpc_server:child_spec(my_server, #{port => 50051, services => [greeter_impl]}).
```

`greeter_impl` 实现 `rebar3 protobuf compile` 生成的 `<pkg>_<svc>_bhvr`。选项见 `beamai_grpc_server` 的
moduledoc，流 API 见 `bgs_stream_ref`，调用上下文见 `bgs_ctx`。四种调用的完整示例：
[examples/route_guide](../../examples/route_guide)；从 grpcbox 迁移：[docs/grpcbox-migration.md](../../docs/grpcbox-migration.md)。

内置服务：

- `health => true`：`grpc.health.v1.Health`（Check / List / Watch）。启动时整个 server 与各服务为 SERVING，
  `beamai_grpc_health:set_status/3` 修改，停机时先全部置为 NOT_SERVING；
- `reflection => true`：`grpc.reflection.v1` 与 `v1alpha` 的 `ServerReflection`，grpcurl 的 `list` / `describe`
  可用（`scripts/check-grpcurl.sh`）。也可以给 `#{deps => all | none}`，`none` 时只回请求的文件、不带传递依赖。

与 grpc-go 的差异：keepalive 只支持 `max_connection_idle`；不做服务端主动 PING、ping strike
（评估见设计 §12）。连接年龄上限 `MAX_CONNECTION_AGE` / `MAX_CONNECTION_AGE_GRACE` 已实现：
选项 `max_connection_age` / `max_connection_age_grace`（毫秒），到期给连接发 GOAWAY，已开着的流照常跑完。

grpc-web（浏览器直连）缺省关；服务端选项 `grpc_web => true` 打开，`grpc_web => #{cors => Origin}`
同时配置 CORS。打开后同一监听也接受 HTTP/1.1，原生 gRPC 仍只走 HTTP/2；支持的 content-type 是
`application/grpc-web[+proto|+json]` 与 `application/grpc-web-text[+proto|+json]`。trailers 按
PROTOCOL-WEB.md 放在响应体最后一帧，text 模式的请求 / 响应 body 都是 base64。
