-module(bgc_fake_dns).
-moduledoc """
测试用的 DNS 服务器（UDP，127.0.0.1，随机端口）：按 `{Name, Type}` 表回答 A / AAAA / TXT，
名字不在表里回 NXDOMAIN。记录每种类型被查询的次数。

    {ok, Dns} = bgc_fake_dns:start(#{{"svc.test", a} => [{127,0,0,1}],
                                     {"_grpc_config.svc.test", txt} => [["grpc_config=[...]"]]}),
    Port = bgc_fake_dns:port(Dns).
""".
%% kernel 的内部头文件，记录字段没有类型
-compile(nowarn_untyped_record).
-include_lib("kernel/src/inet_dns.hrl").

-export([start/1, stop/1, port/1, set/2, queries/2]).

start(Table) ->
    Self = self(),
    Pid = spawn(fun() ->
                        {ok, S} = gen_udp:open(0, [binary, {ip, {127, 0, 0, 1}}, {active, true}]),
                        {ok, P} = inet:port(S),
                        Self ! {self(), port, P},
                        loop(S, Table, #{})
                end),
    receive {Pid, port, P} -> {ok, {Pid, P}} after 5000 -> {error, timeout} end.

stop({Pid, _}) -> exit(Pid, kill), ok.

port({_, P}) -> P.

-doc "换掉整张表。".
set({Pid, _}, Table) -> call(Pid, {set, Table}).

-doc "某类型（a / aaaa / txt）被查询的次数。".
queries({Pid, _}, Type) -> call(Pid, {queries, Type}).

call(Pid, Req) ->
    Ref = make_ref(),
    Pid ! {Ref, self(), Req},
    receive {Ref, R} -> R after 5000 -> error(timeout) end.

loop(S, Table, Count) ->
    receive
        {udp, S, Ip, Port, Pkt} ->
            {ok, #dns_rec{header = H, qdlist = [#dns_query{domain = D, type = T} = Q]}} = inet_dns:decode(Pkt),
            Name = string:lowercase(D),
            Known = lists:any(fun({N, _}) -> N =:= Name end, maps:keys(Table)),
            Answers = [#dns_rr{domain = D, type = T, class = in, ttl = 60, data = Data}
                       || Data <- maps:get({Name, T}, Table, [])],
            Reply = #dns_rec{header = H#dns_header{qr = true, aa = true, ra = true,
                                                   rcode = case Known of true -> ?NOERROR; false -> ?NXDOMAIN end},
                             qdlist = [Q], anlist = Answers},
            ok = gen_udp:send(S, Ip, Port, inet_dns:encode(Reply)),
            loop(S, Table, maps:update_with(T, fun(N) -> N + 1 end, 1, Count));
        {Ref, From, {set, T}} ->
            From ! {Ref, ok},
            loop(S, T, Count);
        {Ref, From, {queries, Type}} ->
            From ! {Ref, maps:get(Type, Count, 0)},
            loop(S, Table, Count)
    end.
