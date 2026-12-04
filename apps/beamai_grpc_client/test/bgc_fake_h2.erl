-module(bgc_fake_h2).
-moduledoc """
测试用的脚本化 HTTP/2 服务端（h2c），直接用 cow_http2 / cow_hpack 收发帧，用来精确注入 GOAWAY、
RST_STREAM、Trailers-Only、不回 PING 等（`bgc_conn_SUITE`）。

`start(Owner, Script, Opts)`：每收完一个请求（END_STREAM）调用
`Script(#{conn := 第几个连接, n := 第几个请求, stream := Id, headers := Hs, body := Bin})`，
返回动作列表：

- `{ok, Body}`：200 + 一条消息（Body 是 protobuf 编码）+ grpc-status 0；
- `{trailers_only, Status, ExtraHs}`；`{headers_then, Status}`：先发响应头再以 Status 结束；
- `{rst, Reason}`；`{goaway, LastStreamId, Code, Debug}`（之后 300 ms 关连接）；`noreply`。

每个请求、每个 PING 都给 Owner 发 `{fake, request, Map}` / `{fake, ping, ConnN}`。
`Opts`：`ack_pings`（缺省 true）、`on_ping => fun(ConnN, PingCount) -> [动作]`、`early`（缺省 false；
true 时收到请求头就调用 Script，不等 END_STREAM，`body` 为空）。
""".
-export([start/3, stop/1, port/1]).

start(Owner, Script, Opts) ->
    Self = self(),
    Pid = spawn(fun() ->
                        {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true},
                                                    {nodelay, true}]),
                        {ok, Port} = inet:port(L),
                        Self ! {fake_port, self(), Port},
                        Counter = counters:new(2, []),
                        accept(L, Owner, Script, Opts, Counter)
                end),
    receive {fake_port, Pid, Port} -> {ok, Pid, Port} after 2000 -> error(fake_start) end.

stop(Pid) -> exit(Pid, kill), ok.

port(Port) -> Port.

accept(L, Owner, Script, Opts, Counter) ->
    case gen_tcp:accept(L) of
        {ok, Sock} ->
            counters:add(Counter, 1, 1),
            N = counters:get(Counter, 1),
            P = spawn(fun() -> receive go -> conn(Sock, N, Owner, Script, Opts, Counter) end end),
            ok = gen_tcp:controlling_process(Sock, P),
            P ! go,
            accept(L, Owner, Script, Opts, Counter);
        {error, _} ->
            ok
    end.

conn(Sock, N, Owner, Script, Opts, Counter) ->
    {ok, <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n">>} = gen_tcp:recv(Sock, 24, 5000),
    ok = gen_tcp:send(Sock, cow_http2:settings(#{})),
    loop(#{sock => Sock, conn => N, owner => Owner, script => Script, opts => Opts, counter => Counter,
           buf => <<>>, dec => cow_hpack:init(), enc => cow_hpack:init(), streams => #{}, pings => 0}).

loop(#{sock := Sock, buf := Buf} = S) ->
    case cow_http2:parse(Buf) of
        {ok, Frame, Rest} -> loop(frame(Frame, S#{buf := Rest}));
        {ignore, Rest} -> loop(S#{buf := Rest});
        more ->
            case gen_tcp:recv(Sock, 0) of
                {ok, Data} -> loop(S#{buf := <<Buf/binary, Data/binary>>});
                {error, _} -> ok
            end;
        _Error -> gen_tcp:close(Sock)
    end.

frame({settings, _}, #{sock := Sock} = S) ->
    ok = gen_tcp:send(Sock, cow_http2:settings_ack()),
    S;
frame({ping, Opaque}, #{sock := Sock, owner := O, conn := N, opts := Opts, pings := P0} = S) ->
    P = P0 + 1,
    O ! {fake, ping, N},
    _ = maps:get(ack_pings, Opts, true) andalso gen_tcp:send(Sock, cow_http2:ping_ack(Opaque)) =:= ok,
    case maps:get(on_ping, Opts, undefined) of
        undefined -> S#{pings := P};
        F -> actions(F(N, P), 0, S#{pings := P})
    end;
frame(Headers, #{dec := D0, streams := Ss, opts := Opts} = S) when element(1, Headers) =:= headers ->
    Id = element(2, Headers),
    IsFin = element(3, Headers),
    Block = element(tuple_size(Headers), Headers),
    {Hs, D} = cow_hpack:decode(Block, D0),
    S1 = S#{dec := D, streams := Ss#{Id => #{headers => Hs, body => <<>>}}},
    case IsFin =:= fin orelse maps:get(early, Opts, false) of
        true -> request(Id, S1);
        false -> S1
    end;
frame({data, Id, IsFin, Data, _Size}, S) ->
    frame({data, Id, IsFin, Data}, S);
frame({data, Id, IsFin, Data}, #{streams := Ss, sock := Sock, opts := Opts} = S) ->
    case Ss of
        #{Id := St = #{body := B}} ->
            _ = byte_size(Data) > 0 andalso
                gen_tcp:send(Sock, [cow_http2:window_update(byte_size(Data)),
                                    cow_http2:window_update(Id, byte_size(Data))]) =:= ok,
            S1 = S#{streams := Ss#{Id := St#{body := <<B/binary, Data/binary>>}}},
            case IsFin =:= fin andalso not maps:get(early, Opts, false) of
                true -> request(Id, S1);
                false -> S1
            end;
        _ -> S
    end;
frame(_Other, S) ->
    S.

request(Id, #{streams := Ss, script := Script, owner := O, conn := N, counter := C} = S) ->
    counters:add(C, 2, 1),
    #{headers := Hs, body := Body} = maps:get(Id, Ss),
    Req = #{conn => N, n => counters:get(C, 2), stream => Id, headers => Hs, body => Body},
    O ! {fake, request, Req},
    actions(Script(Req), Id, S).

actions(As, Id, S) -> lists:foldl(fun(A, Acc) -> action(A, Id, Acc) end, S, As).

action(noreply, _Id, S) -> S;
action({ok, Body}, Id, S0) ->
    S1 = send_headers(Id, nofin, [{<<":status">>, <<"200">>}, {<<"content-type">>, <<"application/grpc">>}], S0),
    ok = gen_tcp:send(maps:get(sock, S1), cow_http2:data(Id, nofin, [<<0, (byte_size(Body)):32>>, Body])),
    send_headers(Id, fin, [{<<"grpc-status">>, <<"0">>}], S1);
action({trailers_only, Status, Extra}, Id, S) ->
    send_headers(Id, fin, [{<<":status">>, <<"200">>}, {<<"content-type">>, <<"application/grpc">>},
                           {<<"grpc-status">>, bg_status:to_header(Status)} | Extra], S);
action({headers_then, Status}, Id, S0) ->
    S1 = send_headers(Id, nofin, [{<<":status">>, <<"200">>}, {<<"content-type">>, <<"application/grpc">>}], S0),
    send_headers(Id, fin, [{<<"grpc-status">>, bg_status:to_header(Status)}], S1);
action({rst, Reason}, Id, #{sock := Sock} = S) ->
    ok = gen_tcp:send(Sock, cow_http2:rst_stream(Id, Reason)),
    S;
action({goaway, Last, Code, Debug}, _Id, #{sock := Sock} = S) ->
    ok = gen_tcp:send(Sock, cow_http2:goaway(Last, Code, Debug)),
    Self = self(),
    spawn(fun() -> timer:sleep(300), exit(Self, kill) end),
    S.

send_headers(Id, IsFin, Hs, #{enc := E0, sock := Sock} = S) ->
    {Block, E} = cow_hpack:encode(Hs, E0),
    ok = gen_tcp:send(Sock, cow_http2:headers(Id, IsFin, Block)),
    S#{enc := E}.
