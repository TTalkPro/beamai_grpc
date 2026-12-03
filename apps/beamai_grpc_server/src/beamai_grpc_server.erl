-module(beamai_grpc_server).
-moduledoc """
gRPC 服务端（designs/grpc-server.md）。基于 cowboy 的 HTTP/2，自定义 `cowboy_stream` 处理器
`bgs_stream` 处理每个流，用户 callback 跑在每个 RPC 一个的 handler 进程里。

```erlang
{ok, _} = beamai_grpc_server:start(my_server, #{
    port => 50051,
    services => [greeter_impl]           %% 实现了生成的 <pkg>_<svc>_bhvr 的模块
}).
```

选项（都可选，除 `services`）：

| 键 | 缺省 | 说明 |
|---|---|---|
| `transport` | `tcp` | `tcp`（h2c，prior knowledge）或 `tls`（ALPN h2） |
| `port` / `ip` | `50051` / 全部地址 | `port => 0` 由系统分配，用 `port/1` 取；`ip => {local, Path}` 是 unix socket（`port` 写 0，路径不超过 108 字节） |
| `tls_opts` | `[]` | `tls` 时的 ssl 选项（证书等） |
| `services` | — | `[ImplModule]`，或 `#{ServiceName => #{module, pb}}` |
| `unary_interceptors` / `stream_interceptors` | `[]` | 第一个在最外层（§6） |
| `max_recv_message_size` | 4 MiB | 超过回 `resource_exhausted` |
| `max_send_message_size` | `infinity` | |
| `compression` | `[]` | 响应压缩算法的偏好顺序；与请求的 `grpc-accept-encoding` 取交集 |
| `max_concurrent_streams` | `100` | HTTP/2 SETTINGS |
| `max_header_size` | 8 KiB | 请求头大小上限 |
| `keepalive` | `#{}` | `max_connection_idle`（毫秒，缺省不限）；见 §7 / README |
| `shutdown_timeout` | `30000` | 优雅停机时等进行中 RPC 的上限 |
| `handler_shutdown` | `5000` | 流结束后 cowboy 清理 handler 进程的超时 |
| `auth` | — | `fun(Peer, Headers) -> ok \| {error, grpc_error()}`，在连接进程里调用 |
| `http2_opts` | `#{}` | 原样交给 cowboy（窗口大小等） |
""".

-export([start/2, stop/1, child_spec/2, port/1]).

-type opts() :: #{services := [module()] | #{binary() => map()}, atom() => term()}.
-export_type([opts/0]).

-doc "启动一个监听。".
-spec start(atom(), opts()) -> {ok, pid()} | {error, term()}.
start(Name, Opts) ->
    {Transport, TransOpts, ProtoOpts} = listener_args(Name, Opts),
    case Transport of
        tcp -> cowboy:start_clear(ref(Name), TransOpts, ProtoOpts);
        tls -> cowboy:start_tls(ref(Name), TransOpts, ProtoOpts)
    end.

-doc """
优雅停机（§8）：不再接受新连接，对每个连接发 GOAWAY，等进行中的 RPC 结束，最多
`shutdown_timeout` 毫秒；到时仍未结束的连接被关闭（客户端看到 `unavailable`）。
""".
-spec stop(atom()) -> ok | {error, not_found}.
stop(Name) ->
    %% 不存在的监听 ranch:suspend_listener 抛 badarg（不是返回 {error, not_found}）
    try ranch:suspend_listener(ref(Name)) of
        ok -> ranch:stop_listener(ref(Name));
        {error, not_found} -> {error, not_found}
    catch
        error:badarg -> {error, not_found}
    end.

-doc "嵌进宿主自己的监督树。".
-spec child_spec(atom(), opts()) -> supervisor:child_spec().
child_spec(Name, Opts) ->
    {Transport, TransOpts, ProtoOpts} = listener_args(Name, Opts),
    Mod = case Transport of tcp -> ranch_tcp; tls -> ranch_ssl end,
    Proto = case Transport of tcp -> cowboy_clear; tls -> cowboy_tls end,
    TransOpts1 = case Transport of
                     tcp -> TransOpts;
                     tls -> add_alpn(TransOpts)
                 end,
    ranch:child_spec(ref(Name), Mod, TransOpts1, Proto, ProtoOpts).

-doc "实际监听的端口（`port => 0` 时用）。".
-spec port(atom()) -> inet:port_number().
port(Name) -> ranch:get_port(ref(Name)).

ref(Name) -> {beamai_grpc_server, Name}.

listener_args(Name, Opts) ->
    Transport = maps:get(transport, Opts, tcp),
    Registry = bgs_registry:build(maps:get(services, Opts)),
    Shutdown = maps:get(shutdown_timeout, Opts, 30000),
    Sock = [{port, maps:get(port, Opts, 50051)}]
        ++ case maps:get(ip, Opts, any) of any -> []; Ip -> [{ip, Ip}] end
        ++ case Transport of tls -> maps:get(tls_opts, Opts, []); tcp -> [] end,
    TransOpts = #{socket_opts => Sock, shutdown => Shutdown},
    Keepalive = maps:get(keepalive, Opts, #{}),
    Config = #{name => Name,
               registry => Registry,
               unary_interceptors => maps:get(unary_interceptors, Opts, []),
               stream_interceptors => maps:get(stream_interceptors, Opts, []),
               max_recv => maps:get(max_recv_message_size, Opts, bg_frame:default_max_recv()),
               max_send => maps:get(max_send_message_size, Opts, infinity),
               compression => maps:get(compression, Opts, []),
               max_header_size => maps:get(max_header_size, Opts, bg_headers:default_max_header_size()),
               auth => maps:get(auth, Opts, undefined),
               handler_shutdown => maps:get(handler_shutdown, Opts, 5000)},
    ProtoOpts = maps:merge(
                  #{protocols => [http2],
                    stream_handlers => [bgs_stream],
                    max_concurrent_streams => maps:get(max_concurrent_streams, Opts, 100),
                    %% gRPC 的流可以长时间安静（bidi），连接空闲不该被 cowboy 的缺省 60 s 关掉
                    idle_timeout => maps:get(max_connection_idle, Keepalive, infinity),
                    inactivity_timeout => infinity,
                    goaway_complete_timeout => Shutdown},
                  maps:get(http2_opts, Opts, #{})),
    {Transport, TransOpts, ProtoOpts#{beamai_grpc_server => Config}}.

add_alpn(#{socket_opts := S} = T) ->
    T#{socket_opts := [{alpn_preferred_protocols, [<<"h2">>]}, {next_protocols_advertised, [<<"h2">>]} | S]}.
