-module(beamai_grpc_client).
-moduledoc """
gRPC 客户端的 channel 管理（designs/grpc-client.md）。调用走 `bgc`（或生成的客户端桩）。

```erlang
{ok, _} = beamai_grpc_client:start_channel(greeter, "dns:///greeter.internal:50051", #{}),
{ok, Resp, _} = helloworld_greeter_client:say_hello(greeter, #{name => <<"x">>}, #{timeout => 1000}).
```

Target 写法见 `bgc_resolver`（`dns:///`、`dns://DNS服务器IP[:端口]/`、`ipv4:`、`ipv6:`、`unix:`、`unix-abstract:`、`host:port`、
`{Host, Port}`、`[{Host, Port}]`；可登记自定义 scheme）。

选项（都可选）：

| 键 | 缺省 | 说明 |
|---|---|---|
| `transport` / `tls_opts` | `tcp` / `[]` | `tcp` 是 h2c（prior knowledge）；`tls` 走 ALPN h2 |
| `lb_policy` | `pick_first` | 或 `round_robin`、`weighted_round_robin`（gRFC A58，designs/orca.md，用缺省配置）、自定义 `bgc_lb` 模块；service config 的 `loadBalancingConfig` 优先 |
| `service_config` | — | JSON 文本或已解码的 map，见 `bgc_service_config`；不合法时 `start_channel` 失败。解析器给了配置时以解析器的为准，这里的是缺省配置 |
| `dns_service_config` | `false` | dns target 每次解析另查 `_grpc_config.<host>` 的 TXT 记录取 service config（gRFC A2，`bgc_resolver_dns`） |
| `compression` | `identity` | 请求压缩算法 |
| `max_recv_message_size` / `max_send_message_size` | 4 MiB / `infinity` | 超过时 `resource_exhausted`；method config 可以再收紧 |
| `unary_interceptors` / `stream_interceptors` | `[]` | 第一个在最外层 |
| `codecs` | `[]` | 自定义编解码模块 |
| `user_agent_prefix` | — | 加在 `grpc-erlang-beamai/<vsn>` 前面 |
| `keepalive` | 关 | `#{time, timeout => 20000, permit_without_calls => false}`（毫秒；`time` 不小于 10 s），见 `bgc_subchannel` |
| `idle_timeout` | 30 min | 没有调用多久后断开所有连接；`infinity` 关闭 |
| `min_resolve_interval` / `resolve_interval` | 30 s / 30 min | dns 重新解析的最小间隔 / 定期刷新 |
| `retry_buffer_size` | 256 KiB | 重试缓存上限（`bgc_call`） |
| `http2_opts` | 流窗口 1 MiB、连接窗口 8 MiB | 原样交给 gun |
| `recv_window` / `send_buffer` | 1 MiB / 1 MiB | 接收背压的窗口；发送方向与 gun 同步的间隔，也是 gun 里每条流积压的上限（gun 给 `local_buffer_size` 时） |
| `binary_log` | 关 | binary logging（gRFC A16，designs/binlog.md）：`#{filter => "*" \| "Svc/*,Svc/M{h:256;m:1024},-Svc/X", sink => fun((binary()) -> any()) \| {Module, Arg}}`；在调用层记录，重试 / hedging 的各次尝试不单独记 |
| `backoff` | 规范值 | `bgc_backoff:new/1` 的选项（连接与解析失败的退避） |
""".

-export([start_channel/3, stop_channel/1, child_spec/3, state/1, parse_target/1]).

-doc "在 `beamai_grpc_client_sup` 下起一个 channel。target / service config 不合法时 `{error, _}`。".
-spec start_channel(term(), term(), map()) -> {ok, pid()} | {error, term()}.
start_channel(Name, Target, Opts) ->
    case bgc_channel:lookup(Name) of
        {ok, _} -> {error, already_started};
        error ->
            try child_spec(Name, Target, Opts) of
                Spec ->
                    case supervisor:start_child(beamai_grpc_client_sup, Spec) of
                        {error, already_present} ->
                            _ = supervisor:delete_child(beamai_grpc_client_sup, Name),
                            supervisor:start_child(beamai_grpc_client_sup, Spec);
                        Other -> Other
                    end
            catch
                error:{bad_target, _} = R -> {error, R};
                error:{bad_service_config, _} = R -> {error, R}
            end
    end.

-doc "停掉 channel：断开所有连接，进行中的调用以 `unavailable` 结束。".
-spec stop_channel(term()) -> ok | {error, not_found}.
stop_channel(Name) ->
    case supervisor:terminate_child(beamai_grpc_client_sup, Name) of
        ok -> ok = supervisor:delete_child(beamai_grpc_client_sup, Name);
        {error, not_found} -> {error, not_found}
    end.

-doc "嵌进自己的监督树用；target 不合法抛 `{bad_target, T}`，service config 不合法抛 `{bad_service_config, R}`。".
-spec child_spec(term(), term(), map()) -> supervisor:child_spec().
child_spec(Name, Target, Opts) ->
    Parsed = case bgc_resolver:parse_target(Target) of
                 {ok, Mod, T} -> {Mod, T};
                 error -> erlang:error({bad_target, Target})
             end,
    case bgc_channel:call_config(Opts) of
        {ok, _} -> ok;
        {error, R} -> erlang:error(R)
    end,
    %% 原样的 target 只给 channelz 显示用
    #{id => Name, start => {bgc_channel_sup, start_link, [Name, Parsed, Opts#{'$target' => Target}]},
      type => supervisor}.

-doc "`idle | connecting | ready | transient_failure | shutdown`（没有这个 channel 时 `shutdown`）。".
-spec state(term()) -> bgc_channel:state().
state(Name) -> bgc_channel:state(Name).

-doc "Target → 静态地址（测试与调试用；dns target 返回 `{dns, {Host, Port}}`）。".
-spec parse_target(term()) -> {ok, [bgc_resolver:address()]} | {ok, {dns, term()}} | {ok, {module(), term()}} | error.
parse_target(T) ->
    case bgc_resolver:parse_target(T) of
        {ok, bgc_resolver_static, As} -> {ok, As};
        {ok, bgc_resolver_dns, HP} -> {ok, {dns, HP}};
        {ok, Mod, X} -> {ok, {Mod, X}};
        error -> error
    end.
