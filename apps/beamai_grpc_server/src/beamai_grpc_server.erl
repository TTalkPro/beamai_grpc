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
| `max_recv_message_size` | 4 MiB | 超过回 `resource_exhausted`；也可以给一张表，按方法（`:path`）或服务名覆盖 |
| `max_send_message_size` | `infinity` | 同上 |
| `max_recv_window` | 1 MiB | 每个流的接收窗口（字节）；调小会让对端更早被流控顶住 |
| `max_pending` | 1 MiB | 已转发但 handler 还没取走的字节上限；超过就不再补窗口 |
| `compression` | `[]` | 响应压缩算法的偏好顺序；与请求的 `grpc-accept-encoding` 取交集 |
| `max_concurrent_streams` | `100` | HTTP/2 SETTINGS |
| `max_header_size` | 8 KiB | 请求头大小上限 |
| `keepalive` | `#{}` | `max_connection_idle`（毫秒，缺省不限）；见 §7 / README |
| `max_connection_age` | 不限 | 连接年龄上限（毫秒）：到期给连接发 GOAWAY（`MAX_CONNECTION_AGE`，§12） |
| `max_connection_age_grace` | `infinity` | 宽限期（毫秒）：发 GOAWAY 之后连接还没结束就杀掉（`MAX_CONNECTION_AGE_GRACE`） |
| `grpc_web` | `false` | 打开 grpc-web（PROTOCOL-WEB.md）：监听 HTTP/1.1（原生 gRPC 仍走 HTTP/2），只接受 `application/grpc-web[+proto|+json]` / `application/grpc-web-text[+proto|+json]` 的请求；给 `#{cors => Origin}` 时附带 CORS 头 |
| `channelz` | `false` | 注册 `grpc.channelz.v1.Channelz`（`bgs_channelz`，gRFC A14）：查看本节点的服务端、连接、channel；数据总是收集，这个选项只决定是否对外提供 |
| `orca` | 关 | ORCA 负载报告（gRFC A51，designs/orca.md）：`#{recorder => Name, per_call => boolean(), oob => boolean(), min_report_interval => Ms}`。打开后每个调用结束时把负载报告放进 trailer `endpoint-load-metrics-bin`（`bgs_orca`；`per_call => false` 时不放）；`oob => true` 时注册 `xds.service.orca.v3.OpenRcaService`（要给 `recorder`，`min_report_interval` 缺省 30 s） |
| `binary_log` | 关 | binary logging（gRFC A16，designs/binlog.md）：`#{filter => "*" \| "Svc/*,Svc/M{h:256;m:1024},-Svc/X", sink => fun((binary()) -> any()) \| {Module, Arg}}`；自带文件 sink 见 `bg_binlog_file` |
| `shutdown_timeout` | `30000` | 优雅停机时等进行中 RPC 的上限 |
| `handler_shutdown` | `5000` | 流结束后 cowboy 清理 handler 进程的超时 |
| `auth` | — | `fun(Peer, Headers) -> ok \| {error, grpc_error()}`，在连接进程里调用 |
| `http2_opts` | `#{}` | 原样交给 cowboy（窗口大小等），覆盖下面的防洪缺省值 |
| `health` | `false` | 注册 `grpc.health.v1.Health`，状态见 `beamai_grpc_health` |
| `reflection` | `false` | 注册 `grpc.reflection.v1` 与 `v1alpha` 的 `ServerReflection`（`bgs_reflection`）；也可给 `#{deps => all \| none}`，`none` 时只回请求的文件、不带依赖 |

cowboy 的 HTTP/2 防洪限制按 gRPC 的流量调高了缺省值（cowboy 原来的值在几千 rps 的 unary 下就会触发，
回 GOAWAY ENHANCE_YOUR_CALM 把正常客户端踢掉）：`max_received_frame_rate` 每秒 100000 帧（cowboy 缺省
10 秒 10000）、`max_reset_stream_rate` 每秒 200 次服务端 RST_STREAM（缺省 10 秒 10 次；服务端在请求方向没
结束时结束流也会发）、`max_cancel_stream_rate` 每秒 1000 次客户端取消（缺省 10 秒 500 次，deadline 到期
的取消在 gRPC 里很常见）。仍能挡住每秒百万级的洪水（CVE-2019-9512/9514/9515/9518、CVE-2023-44487）。

`health => true` 时 `start/2`（或 `child_spec/2` 的监听启动时）把整个 server 和每个服务置为 serving，
`stop/1` 先全部置为 not_serving 再停。
""".

-export([start/2, stop/1, child_spec/2, port/1]).
-export([start_listener/3]).

-type opts() :: #{services := [module()] | #{binary() => map()}, atom() => term()}.
-export_type([opts/0]).

-doc "启动一个监听。".
-spec start(atom(), opts()) -> {ok, pid()} | {error, term()}.
start(Name, Opts) ->
    try listener_args(Name, Opts) of
        Args -> start1(Name, Args)
    catch
        error:{bad_option, _, _} = Why -> {error, Why}
    end.

start1(Name, {Transport, TransOpts, ProtoOpts}) ->
    Res = case Transport of
              tcp -> cowboy:start_clear(ref(Name), TransOpts, ProtoOpts);
              tls -> cowboy:start_tls(ref(Name), TransOpts, ProtoOpts)
          end,
    _ = element(1, Res) =:= ok andalso health_init(Name, ProtoOpts),
    _ = element(1, Res) =:= ok andalso conn_age_init(Name, ProtoOpts),
    _ = element(1, Res) =:= ok andalso channelz_init(Name, ProtoOpts),
    Res.

-doc """
优雅停机（§8）：不再接受新连接，对每个连接发 GOAWAY，等进行中的 RPC 结束，最多
`shutdown_timeout` 毫秒；到时仍未结束的连接被关闭（客户端看到 `unavailable`）。
""".
-spec stop(atom()) -> ok | {error, not_found}.
stop(Name) ->
    %% 不存在的监听 ranch:suspend_listener 抛 badarg（不是返回 {error, not_found}）
    Health = health_enabled(Name),
    _ = Health andalso beamai_grpc_health:shutdown(Name),
    ok = bgs_conn_age:stop(Name),
    _ = persistent_term:erase({bgs_channelz, Name}),
    Res = try ranch:suspend_listener(ref(Name)) of
              ok -> ranch:stop_listener(ref(Name));
              {error, not_found} -> {error, not_found}
          catch
              error:badarg -> {error, not_found}
          end,
    _ = Health andalso beamai_grpc_health:clear(Name),
    Res.

-doc "嵌进宿主自己的监督树。选项不合法时抛 `{bad_option, Key, Value}`。".
-spec child_spec(atom(), opts()) -> supervisor:child_spec().
child_spec(Name, Opts) ->
    {Transport, TransOpts, ProtoOpts} = listener_args(Name, Opts),
    Mod = case Transport of tcp -> ranch_tcp; tls -> ranch_ssl end,
    Proto = case Transport of tcp -> cowboy_clear; tls -> cowboy_tls end,
    TransOpts1 = case Transport of
                     tcp -> TransOpts;
                     tls -> add_alpn(TransOpts, grpc_web(Opts))
                 end,
    #{start := MFA} = Spec = ranch:child_spec(ref(Name), Mod, TransOpts1, Proto, ProtoOpts),
    %% 监听起来之后要设 health 的初始状态：包一层启动函数（child_spec 本身没有副作用）
    Spec#{start := {?MODULE, start_listener, [Name, ProtoOpts, MFA]}}.

-doc false.
start_listener(Name, ProtoOpts, {M, F, A}) ->
    Res = apply(M, F, A),
    _ = element(1, Res) =:= ok andalso health_init(Name, ProtoOpts),
    _ = element(1, Res) =:= ok andalso conn_age_init(Name, ProtoOpts),
    _ = element(1, Res) =:= ok andalso channelz_init(Name, ProtoOpts),
    Res.

%% channelz（designs/channelz.md）：登记 server 与监听，拥有者是 ranch 的监听监督进程（监听停了就注销）。
%% server 连接在第一个流到来时由 bgs_stream 登记，父实体 id 放在 persistent_term
channelz_init(Name, #{beamai_grpc_server := #{cz_calls := Calls}}) ->
    Ref = ref(Name),
    Owner = ranch_server:get_listener_sup(Ref),
    Label = io_lib:format("~0tp", [Name]),
    Id = bg_channelz:register(server, 0, Label, fun() -> bg_channelz:call_data(Calls) end, Owner),
    _ = bg_channelz:register(listen_socket, Id, Label,
                             fun() -> #{local => bg_channelz:address(ranch:get_addr(Ref))} end, Owner),
    persistent_term:put({bgs_channelz, Name}, Id),
    ok.

%% 连接年龄上限（§12）：每个 server 一个进程，定期扫描连接、到期发 GOAWAY
conn_age_init(Name, #{beamai_grpc_server := Config}) ->
    case maps:get(max_connection_age, Config, infinity) of
        Age when is_integer(Age), Age > 0 ->
            Grace = maps:get(max_connection_age_grace, Config, infinity),
            case bgs_conn_age:start(Name, Age, Grace) of
                {ok, _} -> ok;
                {error, Why} ->
                    logger:error("beamai_grpc_server: cannot start connection age monitor: ~0tp", [Why])
            end;
        _ ->
            %% 没配（例如 child_spec 换了选项重启）：停掉上一次留下的
            bgs_conn_age:stop(Name)
    end.

health_init(Name, #{beamai_grpc_server := #{health := true, services := Svcs}}) ->
    beamai_grpc_health:init_server(Name, Svcs);
health_init(_Name, _) -> ok.

health_enabled(Name) ->
    try ranch:get_protocol_options(ref(Name)) of
        #{beamai_grpc_server := #{health := H}} -> H;
        _ -> false
    catch
        _:_ -> false
    end.

-doc "实际监听的端口（`port => 0` 时用）。".
-spec port(atom()) -> inet:port_number().
port(Name) -> ranch:get_port(ref(Name)).

ref(Name) -> {beamai_grpc_server, Name}.

listener_args(Name, Opts) ->
    ok = validate(Opts),
    Transport = maps:get(transport, Opts, tcp),
    Health = maps:get(health, Opts, false),
    Reflection = maps:get(reflection, Opts, false),
    Registry = bgs_registry:build(builtin_services(Opts, Health, Reflection)),
    Shutdown = maps:get(shutdown_timeout, Opts, 30000),
    Sock = [{port, maps:get(port, Opts, 50051)}]
        ++ case maps:get(ip, Opts, any) of any -> []; Ip -> [{ip, Ip}] end
        ++ case Transport of tls -> maps:get(tls_opts, Opts, []); tcp -> [] end,
    TransOpts = #{socket_opts => Sock, shutdown => Shutdown},
    Keepalive = maps:get(keepalive, Opts, #{}),
    Config = #{name => Name,
               registry => Registry,
               services => lists:usort([S || _ := #{service := S} <- Registry]),
               health => Health,
               reflection => Reflection,
               unary_interceptors => maps:get(unary_interceptors, Opts, []),
               stream_interceptors => maps:get(stream_interceptors, Opts, []),
               max_recv => maps:get(max_recv_message_size, Opts, bg_frame:default_max_recv()),
               max_send => maps:get(max_send_message_size, Opts, infinity),
               max_recv_window => maps:get(max_recv_window, Opts, 1048576),
               max_pending => maps:get(max_pending, Opts, 1048576),
               compression => maps:get(compression, Opts, []),
               max_header_size => maps:get(max_header_size, Opts, bg_headers:default_max_header_size()),
               auth => maps:get(auth, Opts, undefined),
               max_connection_age => maps:get(max_connection_age, Opts, infinity),
               max_connection_age_grace => maps:get(max_connection_age_grace, Opts, infinity),
               grpc_web => grpc_web(Opts),
               binary_log => binary_log(Opts),
               cz_calls => bg_channelz:call_counters(),
               orca => maps:get(orca, Opts, undefined),
               handler_shutdown => maps:get(handler_shutdown, Opts, 5000)},
    ProtoOpts = maps:merge(
                  #{protocols => protocols(grpc_web(Opts)),
                    stream_handlers => [bgs_stream],
                    max_concurrent_streams => maps:get(max_concurrent_streams, Opts, 100),
                    %% gRPC 的流可以长时间安静（bidi），连接空闲不该被 cowboy 的缺省 60 s 关掉
                    idle_timeout => maps:get(max_connection_idle, Keepalive, infinity),
                    inactivity_timeout => infinity,
                    %% 防洪限制按 gRPC 调高（见 moduledoc）
                    max_received_frame_rate => {100000, 1000},
                    max_reset_stream_rate => {200, 1000},
                    max_cancel_stream_rate => {1000, 1000},
                    %% 优雅关闭（停机、连接年龄到期）时等流结束的上限。配了连接年龄时取它的宽限期
                    %% （infinity 就是不限）；停机仍受 ranch 的 shutdown（= shutdown_timeout）约束
                    goaway_complete_timeout => goaway_timeout(Opts, Shutdown)},
                  maps:get(http2_opts, Opts, #{})),
    {Transport, TransOpts, ProtoOpts#{beamai_grpc_server => Config}}.

goaway_timeout(Opts, Shutdown) ->
    case {maps:get(max_connection_age, Opts, infinity), maps:get(max_connection_age_grace, Opts, infinity)} of
        {infinity, _} -> Shutdown;
        {_, infinity} -> infinity;
        {_, Grace} -> max(Shutdown, Grace)
    end.

%% 几个容易写错、写错了要到运行时才暴露的选项，启动时就检查
validate(Opts) ->
    Checks = [{max_connection_age, fun(V) -> V =:= infinity orelse (is_integer(V) andalso V > 0) end},
              {max_connection_age_grace, fun(V) -> V =:= infinity orelse (is_integer(V) andalso V >= 0) end},
              {reflection, fun(V) -> is_boolean(V) orelse
                                         (is_map(V) andalso lists:member(maps:get(deps, V, all), [all, none])
                                          andalso maps:size(maps:without([deps], V)) =:= 0) end},
              {grpc_web, fun(V) -> is_boolean(V) orelse
                                       (is_map(V) andalso is_binary(maps:get(cors, V, <<>>))
                                        andalso maps:size(maps:without([cors], V)) =:= 0) end},
              {max_recv_window, fun(V) -> is_integer(V) andalso V > 0 end},
              {channelz, fun erlang:is_boolean/1},
              {orca, fun valid_orca/1},
              {max_pending, fun(V) -> is_integer(V) andalso V > 0 end}],
    lists:foreach(fun({K, Ok}) ->
                          case maps:find(K, Opts) of
                              {ok, V} -> Ok(V) orelse error({bad_option, K, V});
                              error -> ok
                          end
                  end, Checks).

valid_orca(#{} = O) ->
    maps:size(maps:without([recorder, per_call, oob, min_report_interval], O)) =:= 0
        andalso is_boolean(maps:get(oob, O, false)) andalso is_boolean(maps:get(per_call, O, true))
        andalso (maps:get(oob, O, false) =:= false orelse maps:is_key(recorder, O))
        andalso case maps:get(min_report_interval, O, 30000) of
                    I when is_integer(I), I > 0 -> true;
                    _ -> false
                end;
valid_orca(_) -> false.

binary_log(Opts) ->
    case maps:find(binary_log, Opts) of
        error -> undefined;
        {ok, V} ->
            case bg_binlog:compile(V) of
                {ok, B} -> B;
                {error, _} -> error({bad_option, binary_log, V})
            end
    end.

%% grpc-web 打开时也监听 HTTP/1.1（浏览器）；原生 gRPC 仍然只走 HTTP/2
protocols(false) -> [http2];
protocols(_) -> [http2, http].

grpc_web(Opts) ->
    case maps:get(grpc_web, Opts, false) of
        false -> false;
        true -> #{};
        Map when is_map(Map) -> Map
    end.

%% health / reflection 加进服务表（两种写法统一成 map）
builtin_services(Opts, Health, Reflection) ->
    Services = case maps:get(services, Opts) of
                   L when is_list(L) -> maps:from_list([{Svc, #{module => M, pb => Pb}}
                                                        || M <- L, {Pb, #{name := Svc}} <- [bgs_registry:bhvr_of(M)]]);
                   M -> M
               end,
    H = case Health of
            true -> #{<<"grpc.health.v1.Health">> => #{module => beamai_grpc_health, pb => grpc_health_v1_health_pb}};
            false -> #{}
        end,
    R = case Reflection of
            true -> #{<<"grpc.reflection.v1.ServerReflection">> =>
                          #{module => bgs_reflection, pb => grpc_reflection_v1_reflection_pb},
                      <<"grpc.reflection.v1alpha.ServerReflection">> =>
                          #{module => bgs_reflection, pb => grpc_reflection_v1alpha_reflection_pb}};
            Map when is_map(Map) -> #{<<"grpc.reflection.v1.ServerReflection">> =>
                                         #{module => bgs_reflection, pb => grpc_reflection_v1_reflection_pb},
                                     <<"grpc.reflection.v1alpha.ServerReflection">> =>
                                         #{module => bgs_reflection, pb => grpc_reflection_v1alpha_reflection_pb}};
            false -> #{}
        end,
    C = case maps:get(channelz, Opts, false) of
            true -> #{<<"grpc.channelz.v1.Channelz">> => #{module => bgs_channelz, pb => grpc_channelz_v1_channelz_pb}};
            false -> #{}
        end,
    O = case maps:get(orca, Opts, undefined) of
            #{oob := true} -> #{<<"xds.service.orca.v3.OpenRcaService">> =>
                                    #{module => bgs_orca_service, pb => xds_service_orca_v3_orca_pb}};
            _ -> #{}
        end,
    maps:merge(maps:merge(maps:merge(maps:merge(H, R), C), O), Services).

add_alpn(#{socket_opts := S} = T, Web) ->
    Protocols = case Web of
                    false -> [<<"h2">>];
                    _ -> [<<"h2">>, <<"http/1.1">>]
                end,
    T#{socket_opts := [{alpn_preferred_protocols, Protocols},
                       {next_protocols_advertised, Protocols} | S]}.
