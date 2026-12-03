-module(beamai_grpc_client).
-moduledoc """
gRPC 客户端的 channel 管理（designs/grpc-client.md）。调用走 `bgc`（或生成的客户端桩）。

```erlang
{ok, _} = beamai_grpc_client:start_channel(greeter, [{"localhost", 50051}], #{}),
{ok, Resp, _} = helloworld_greeter_client:say_hello(greeter, #{name => <<"x">>}, #{timeout => 1000}).
```

Target（M9 只有静态地址）：`{Host, Port}`、`[{Host, Port}]`，或字符串 / 二进制 `"host:port"`、
`"ipv4:1.2.3.4:50051,1.2.3.5:50051"`、`"ipv6:[::1]:50051"`（不做 DNS 刷新，主机名由 gun 解析）。

选项（都可选）：

| 键 | 缺省 | 说明 |
|---|---|---|
| `transport` / `tls_opts` | `tcp` / `[]` | `tcp` 是 h2c（prior knowledge）；`tls` 走 ALPN h2 |
| `compression` | `identity` | 请求压缩算法 |
| `max_recv_message_size` / `max_send_message_size` | 4 MiB / `infinity` | 超过时 `resource_exhausted` |
| `unary_interceptors` / `stream_interceptors` | `[]` | 第一个在最外层 |
| `codecs` | `[]` | 自定义编解码模块 |
| `user_agent_prefix` | — | 加在 `grpc-erlang-beamai/<vsn>` 前面 |
| `http2_opts` | 流窗口 1 MiB、连接窗口 8 MiB | 原样交给 gun |
| `recv_window` / `send_buffer` | 1 MiB / 1 MiB | 接收背压的窗口；发送方向与 gun 同步的间隔（`bgc_call`） |
| `backoff` | 规范值 | `bgc_backoff:new/1` 的选项 |
""".

-export([start_channel/3, stop_channel/1, child_spec/3, state/1, parse_target/1]).

-doc "在 `beamai_grpc_client_sup` 下起一个 channel。".
-spec start_channel(term(), term(), map()) -> {ok, pid()} | {error, term()}.
start_channel(Name, Target, Opts) ->
    case bgc_channel:lookup(Name) of
        {ok, _} -> {error, already_started};
        error ->
            case child_spec(Name, Target, Opts) of
                #{} = Spec ->
                    case supervisor:start_child(beamai_grpc_client_sup, Spec) of
                        {error, already_present} ->
                            _ = supervisor:delete_child(beamai_grpc_client_sup, Name),
                            supervisor:start_child(beamai_grpc_client_sup, Spec);
                        Other -> Other
                    end
            end
    end.

-doc "停掉 channel：断开所有连接，进行中的调用以 `unavailable` 结束。".
-spec stop_channel(term()) -> ok | {error, not_found}.
stop_channel(Name) ->
    case supervisor:terminate_child(beamai_grpc_client_sup, Name) of
        ok -> ok = supervisor:delete_child(beamai_grpc_client_sup, Name);
        {error, not_found} -> {error, not_found}
    end.

-doc "嵌进自己的监督树用；Target 不合法时抛 `{bad_target, Target}`。".
-spec child_spec(term(), term(), map()) -> supervisor:child_spec().
child_spec(Name, Target, Opts) ->
    Addrs = case parse_target(Target) of
                {ok, A} -> A;
                error -> erlang:error({bad_target, Target})
            end,
    #{id => Name, start => {bgc_channel_sup, start_link, [Name, Addrs, Opts]}, type => supervisor}.

-doc "`idle | connecting | ready | transient_failure | shutdown`（没有这个 channel 时 `shutdown`）。".
-spec state(term()) -> bgc_channel:state().
state(Name) -> bgc_channel:state(Name).

-doc "Target → 地址列表。".
-spec parse_target(term()) -> {ok, [bgc_channel:address()]} | error.
parse_target({H, P}) when is_integer(P) -> {ok, [{H, P}]};
parse_target([{_, P} | _] = L) when is_integer(P) ->
    case lists:all(fun({_, Port}) -> is_integer(Port) andalso Port > 0 andalso Port < 65536;
                      (_) -> false
                   end, L) of
        true -> {ok, L};
        false -> error
    end;
parse_target(B) when is_binary(B) -> parse_target(binary_to_list(B));
parse_target("ipv4:" ++ L) -> parse_list(L, ipv4);
parse_target("ipv6:" ++ L) -> parse_list(L, ipv6);
parse_target("dns:///" ++ HP) -> parse_list(HP, dns);
parse_target(S) when is_list(S), S =/= [] -> parse_list(S, dns);
parse_target(_) -> error.

parse_list(L, Kind) ->
    try
        {ok, [hostport(string:trim(E), Kind) || E <- string:lexemes(L, ","), E =/= ""]}
    catch
        _:_ -> error
    end.

hostport("[" ++ Rest, _) ->
    [H, ":" ++ P] = string:split(Rest, "]"),
    {ok, Ip} = inet:parse_ipv6strict_address(H),
    {Ip, port(P)};
hostport(HP, Kind) ->
    [H, P] = string:split(HP, ":", trailing),
    Host = case Kind of
               ipv4 -> {ok, Ip} = inet:parse_ipv4strict_address(H), Ip;
               _ -> true = H =/= "", H
           end,
    {Host, port(P)}.

port(P) ->
    N = list_to_integer(P),
    true = N > 0 andalso N < 65536,
    N.
