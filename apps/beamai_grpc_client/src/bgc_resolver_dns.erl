-module(bgc_resolver_dns).
-moduledoc """
dns 解析器（`bgc_resolver`）：`inet:getaddrs/2`（系统解析，含 /etc/hosts），IPv4 和 IPv6 都查。
IP 字面量直接用。authority（`dns://8.8.8.8/host:port`）不支持，给了就是解析失败。

重新解析由 channel 触发（连接断开、所有地址都连不上），受最小间隔（缺省 30 s）限制；另有
定期刷新（缺省 30 min），见 `bgc_channel`。
""".
-behaviour(bgc_resolver).

-export([parse/1, resolve/2, dynamic/0, port/1]).

parse("dns:///" ++ HP) -> host_port(HP);
parse("dns://" ++ _) -> error;
parse("dns:" ++ HP) -> host_port(HP);
parse(HP) -> host_port(HP).

dynamic() -> true.

resolve({Host, Port}, _Opts) when is_tuple(Host) -> {ok, [{Host, Port}]};
resolve({Host, Port}, _Opts) ->
    V4 = getaddrs(Host, inet),
    V6 = getaddrs(Host, inet6),
    case V4 ++ V6 of
        [] -> {error, {nxdomain, Host}};
        Ips -> {ok, [{Ip, Port} || Ip <- Ips]}
    end.

getaddrs(Host, Family) ->
    case inet:getaddrs(Host, Family) of
        {ok, Ips} -> Ips;
        {error, _} -> []
    end.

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
