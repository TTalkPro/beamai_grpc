-module(bgc_resolver_dns).
-moduledoc """
dns 解析器（`bgc_resolver`）。

- 不带 authority（`dns:///host:port`、`host:port`）：`inet:getaddrs/2`（系统解析，含 /etc/hosts），
  IPv4 和 IPv6 都查；
- 带 authority（`dns://10.0.0.53/host:port`、`dns://[::1]:5353/host:port`）：直接问这个 DNS 服务器
  （`inet_res`，A 与 AAAA），不读 /etc/hosts。authority 只能是 IP 字面量（可带端口，缺省 53）；
- IP 字面量直接用。

service config（gRFC A2）：channel 选项 `dns_service_config => true` 时，每次解析另查
`_grpc_config.<host>` 的 TXT 记录，按 `bgc_service_config:from_txt/2` 选出这个客户端的配置。缺省不查
（grpc-java 也缺省关；打开后每次解析多一次 DNS 查询）。查不到记录（包括查询失败）时 channel 用
`service_config` 选项给的缺省配置。

重新解析由 channel 触发（连接断开、所有地址都连不上），受最小间隔（缺省 30 s）限制；另有
定期刷新（缺省 30 min），见 `bgc_channel`。
""".
-behaviour(bgc_resolver).

-export([parse/1, resolve/2, dynamic/0, port/1]).

%% 每次查询的超时与重试（inet_res）
-define(RES_OPTS, [{timeout, 2000}, {retry, 2}]).

parse("dns:///" ++ HP) -> host_port(HP);
parse("dns://" ++ Rest) ->
    case string:split(Rest, "/") of
        [Auth, HP] when Auth =/= "" ->
            case {authority(Auth), host_port(HP)} of
                {{ok, Ns}, {ok, {H, P}}} -> {ok, {H, P, [Ns]}};
                _ -> error
            end;
        _ -> error
    end;
parse("dns:" ++ HP) -> host_port(HP);
parse(HP) -> host_port(HP).

dynamic() -> true.

resolve({Host, Port}, Opts) -> resolve({Host, Port, default}, Opts);
resolve({Host, Port, Ns}, Opts) ->
    case addrs(Host, Ns) of
        [] -> {error, {nxdomain, Host}};
        Ips ->
            As = [{Ip, Port} || Ip <- Ips],
            case maps:get(dns_service_config, Opts, false) of
                true when not is_tuple(Host) -> {ok, As, #{service_config => txt_config(Host, Ns)}};
                _ -> {ok, As}
            end
    end.

addrs(Host, _Ns) when is_tuple(Host) -> [Host];
addrs(Host, default) -> getaddrs(Host, inet) ++ getaddrs(Host, inet6);
addrs(Host, Ns) ->
    Opts = [{nameservers, Ns} | ?RES_OPTS],
    inet_res:lookup(Host, in, a, Opts) ++ inet_res:lookup(Host, in, aaaa, Opts).

getaddrs(Host, Family) ->
    case inet:getaddrs(Host, Family) of
        {ok, Ips} -> Ips;
        {error, _} -> []
    end.

txt_config(Host, Ns) ->
    Opts = case Ns of default -> ?RES_OPTS; _ -> [{nameservers, Ns} | ?RES_OPTS] end,
    {ok, Me} = inet:gethostname(),
    bgc_service_config:from_txt(inet_res:lookup("_grpc_config." ++ Host, in, txt, Opts), Me).

%% DNS 服务器：IP 字面量，可带端口
authority("[" ++ Rest) ->
    case string:split(Rest, "]") of
        [H, ""] -> ns(inet:parse_ipv6strict_address(H), "53");
        [H, ":" ++ P] -> ns(inet:parse_ipv6strict_address(H), P);
        _ -> error
    end;
authority(A) ->
    case string:split(A, ":") of
        [H] -> ns(inet:parse_ipv4strict_address(H), "53");
        [H, P] -> ns(inet:parse_ipv4strict_address(H), P);
        _ -> error
    end.

ns({ok, Ip}, P) -> try {ok, {Ip, port(P)}} catch _:_ -> error end;
ns(_, _) -> error.

host_port("[" ++ Rest) ->
    case string:split(Rest, "]") of
        [H, ""] -> ip6(H, 443);
        [H, ":" ++ P] -> try ip6(H, port(P)) catch _:_ -> error end;
        _ -> error
    end;
host_port(HP) ->
    case string:split(HP, ":", trailing) of
        [H] when H =/= "" -> {ok, {host(H), 443}};
        [H, P] when H =/= "" -> try {ok, {host(H), port(P)}} catch _:_ -> error end;
        _ -> error
    end.

ip6(H, P) ->
    case inet:parse_ipv6strict_address(H) of
        {ok, Ip} -> {ok, {Ip, P}};
        _ -> error
    end.

host(H) ->
    case inet:parse_ipv4strict_address(H) of
        {ok, Ip} -> Ip;
        _ -> H
    end.

-doc "端口字符串 → 1..65535（否则抛错）。".
-spec port(string()) -> inet:port_number().
port(P) ->
    N = list_to_integer(P),
    true = N > 0 andalso N < 65536,
    N.
