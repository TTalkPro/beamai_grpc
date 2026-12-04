-module(bgc_test_impl).
-moduledoc """
测试用服务 `bgctest.Echo` 的实现（proto 在 `bgc_SUITE` 里生成）。请求的 `text` 字段当指令：

- `"echo"`（缺省）：原样返回；`"sleep:<ms>"`：先睡；`"crash"`：抛异常；`"error"`：返回带 details 的错误；
  `"throw"`：`bg_error:raise/2`；`"md"`：把请求 metadata 放进响应头和 trailers；`"big"`：返回 n 字节的 blob；
  `"report"`：先把自己的 pid 发给测试进程（`persistent_term` 里的 `{bgc_test, owner}`）再睡 n 毫秒。
""".

-export([unary/2, server_stream/2, client_stream/1, bidi/1]).

owner() -> persistent_term:get({bgc_test, owner}).

unary(#{text := <<"sleep:", Ms/binary>>} = Req, Ctx) ->
    timer:sleep(binary_to_integer(Ms)),
    {ok, Req, Ctx};
unary(#{text := <<"crash">>}, _Ctx) ->
    erlang:error(secret_internal_reason);
unary(#{text := <<"error">>}, _Ctx) ->
    {error, bg_error:new(invalid_argument, "bad text", [bg_error:bad_request([{"text", "is bad"}])])};
unary(#{text := <<"throw">>}, _Ctx) ->
    bg_error:raise(permission_denied, "nope");
unary(#{text := <<"md">>} = Req, Ctx) ->
    Md = [KV || {K, _} = KV <- bgs_ctx:metadata(Ctx), binary:match(K, <<"x-">>) =/= nomatch],
    {ok, Req, bgs_ctx:set_trailers(bgs_ctx:set_headers(Ctx, Md), Md)};
unary(#{text := <<"big">>, n := N}, Ctx) ->
    {ok, #{blob => binary:copy(<<"x">>, N)}, Ctx};
unary(#{text := <<"report">>, n := N} = Req, Ctx) ->
    owner() ! {handler, self()},
    timer:sleep(N),
    {ok, Req, Ctx};
unary(#{text := <<"badreturn">>}, _Ctx) ->
    whatever;
%% ORCA：按调用记录（服务端开了 orca 时进 trailer）
unary(#{text := <<"orca">>} = Req, Ctx) ->
    bgs_orca:record(qps, 7),
    bgs_orca:record_request_cost(<<"db">>, 3),
    bgs_orca:record_utilization(<<"queue">>, 0.25),
    {ok, Req, Ctx};
%% 回答是哪个服务端处理的（负载均衡测试）
unary(#{text := <<"whoami">>}, Ctx) ->
    {ok, #{text => atom_to_binary(bgs_ctx:server(Ctx))}, Ctx};
unary(Req, Ctx) ->
    {ok, Req#{text => maps:get(text, Req, <<>>)}, Ctx}.

%% n 条消息，第 i 条 text = "<i>"；"report" 时每条发完通知测试进程（测发送背压）
server_stream(#{text := <<"report">>, n := N} = Req, S) ->
    owner() ! {handler, self()},
    lists:foreach(fun(I) ->
                          ok = bgs_stream_ref:send(S, #{n => I, blob => maps:get(blob, Req, <<>>)}),
                          owner() ! {sent, I}
                  end, lists:seq(1, N)),
    ok;
server_stream(#{text := <<"sleep">>, n := N}, S) ->
    owner() ! {handler, self()},
    ok = bgs_stream_ref:send(S, #{n => 0}),
    timer:sleep(N),
    ok;
server_stream(#{text := <<"error_after">>}, S) ->
    ok = bgs_stream_ref:send(S, #{n => 1}),
    {error, bg_error:new(aborted, "stopped")};
server_stream(#{n := N}, S) ->
    S1 = bgs_stream_ref:set_trailers(S, [{<<"x-count">>, integer_to_binary(N)}]),
    [ok = bgs_stream_ref:send(S1, #{text => integer_to_binary(I), n => I}) || I <- lists:seq(1, N)],
    ok.

%% 收完全部消息，返回 text 拼接、n 求和；第一条 text = "noread:<ms>" 时先睡（测接收背压），
%% 睡醒后把邮箱长度报给测试进程
client_stream(S) ->
    case bgs_stream_ref:recv(S) of
        {ok, #{text := <<"noread:", Ms/binary>>}, S1} ->
            owner() ! {handler, self()},
            timer:sleep(binary_to_integer(Ms)),
            {message_queue_len, Q} = process_info(self(), message_queue_len),
            owner() ! {queue_len, Q},
            collect(S1, [], 1);
        {ok, #{text := T, n := N}, S1} -> collect(S1, [T], N);
        eos -> {ok, #{text => <<>>, n => 0}}
    end.

collect(S, Ts, N) ->
    case bgs_stream_ref:recv(S) of
        {ok, #{text := T, n := M}, S1} -> collect(S1, [T | Ts], N + M);
        eos -> {ok, #{text => iolist_to_binary(lists:reverse(Ts)), n => N}, S}
    end.

%% 收一条回一条；先发响应头（带 x-bidi）
bidi(S) ->
    ok = bgs_stream_ref:send_headers(S, [{<<"x-bidi">>, <<"1">>}]),
    bidi_loop(S).

bidi_loop(S) ->
    case bgs_stream_ref:recv(S) of
        {ok, #{text := <<"stop">>}, _} -> {error, bg_error:new(cancelled, "client asked to stop")};
        {ok, Msg, S1} -> ok = bgs_stream_ref:send(S1, Msg), bidi_loop(S1);
        eos -> ok
    end.
