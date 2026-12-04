-module(bgs_handler).
-moduledoc """
handler 进程（grpc-server.md §3、§4）：每个 RPC 一个，由 `bgs_stream` 在连接进程里
`proc_lib:spawn_link` 出来并以 `{spawn, Pid, Shutdown}` 登记给 cowboy。在这里解码请求、
跑拦截器链和用户 callback、编码响应，结果以消息交回连接进程。

结束时（`cmd/2` 交出 `finish` / `unary`）服务端开了 `orca` 就由 `bgs_orca:add_trailer/2` 加上负载报告。

错误（§4）：callback 返回 `{error, grpc_error()}` 或 `throw({grpc_error, E})` 按 E 结束；
其余异常回 `unknown`（消息里不带原因），同时写 logger 并发 telemetry exception 事件。
""".

-export([run/1]).

-doc false.
-spec run(map()) -> ok.
run(#{entry := #{kind := Kind}} = A) ->
    Result = try dispatch(Kind, A)
             catch
                 throw:{grpc_error, #{status := _} = E} -> {error, E};
                 Class:Reason:Stack ->
                     #{entry := #{path := Path}, t0 := T0, meta := Meta} = A,
                     logger:error("beamai_grpc_server: handler for ~ts crashed: ~0tp:~0tp~n~0tp",
                                  [Path, Class, Reason, Stack]),
                     bg_telemetry:exception(bg_telemetry:server_rpc(), T0, Class, Reason, Stack, Meta),
                     {error, bg_error:from_exception(Class, Reason, Stack)}
             end,
    case Result of
        done -> ok;
        {error, #{status := _} = Err} -> cmd(A, {finish, Err})
    end.

dispatch(unary, #{entry := #{module := M, function := F}, ctx := Ctx} = A) ->
    S = bgs_stream_ref:new(A, Ctx),
    case recv_one(S) of
        {ok, Req} ->
            Chain = chain(maps:get(unary_interceptors, A), info(A), fun(R, C) -> M:F(R, C) end),
            case Chain(Req, Ctx) of
                {ok, Resp, Ctx1} -> reply_unary(A, S, Resp, Ctx1);
                {ok, Resp} -> reply_unary(A, S, Resp, Ctx);
                {error, #{status := _}} = E -> E;
                Other -> erlang:error({bad_return, Other})
            end;
        {error, _} = E -> E
    end;
dispatch(server_stream, #{entry := #{module := M, function := F}, ctx := Ctx} = A) ->
    S = bgs_stream_ref:new(A, Ctx),
    case recv_one(S) of
        {ok, Req} ->
            Chain = chain(maps:get(stream_interceptors, A), info(A), fun(S1, _C) -> M:F(Req, S1) end),
            stream_result(A, Chain(S, Ctx));
        {error, _} = E -> E
    end;
dispatch(client_stream, #{entry := #{module := M, function := F}, ctx := Ctx} = A) ->
    S = bgs_stream_ref:new(A, Ctx),
    Chain = chain(maps:get(stream_interceptors, A), info(A), fun(S1, _C) -> M:F(S1) end),
    case Chain(S, Ctx) of
        {ok, Resp, S1} -> send_last(A, S1, Resp);
        {ok, Resp} -> send_last(A, S, Resp);
        {error, #{status := _}} = E -> E;
        Other -> erlang:error({bad_return, Other})
    end;
dispatch(bidi, #{entry := #{module := M, function := F}, ctx := Ctx} = A) ->
    S = bgs_stream_ref:new(A, Ctx),
    Chain = chain(maps:get(stream_interceptors, A), info(A), fun(S1, _C) -> M:F(S1) end),
    stream_result(A, Chain(S, Ctx)).

stream_result(A, ok) -> cmd(A, {finish, #{status => ok}}), done;
stream_result(_A, {error, #{status := _}} = E) -> E;
stream_result(_A, Other) -> erlang:error({bad_return, Other}).

send_last(A, S, Resp) ->
    case bgs_stream_ref:send(S, Resp) of
        ok -> cmd(A, {finish, #{status => ok}}), done;
        {error, cancelled} -> exit({shutdown, cancelled});
        {error, _} = E -> E
    end.

%% unary / server streaming：恰好一条请求消息
recv_one(S) ->
    case bgs_stream_ref:recv(S) of
        {ok, Req, _} ->
            case bgs_stream_ref:recv(S) of
                eos -> {ok, Req};
                {ok, _, _} -> {error, bg_error:new(internal, "more than one request message for a unary request")};
                {error, cancelled} -> exit({shutdown, cancelled});
                {error, _} = E -> E
            end;
        eos -> {error, bg_error:new(internal, "missing request message")};
        {error, cancelled} -> exit({shutdown, cancelled});
        {error, _} = E -> E
    end.

%% 编码响应，头 + 消息 + trailers 一次交给连接进程（unary 不需要发送确认）
reply_unary(#{codec := Codec, max_send := Max} = A, S, Resp, Ctx) ->
    #{entry := #{pb_module := Pb, output := Out}} = A,
    Enc = bgs_ctx:compression(Ctx),
    case bg_codec:encode(Codec, Resp, #{type => Out, pb_module => Pb}) of
        {ok, Bin} ->
            case bg_frame:encode(Bin, #{compress => Enc, max_send => Max}) of
                {ok, Frame} ->
                    _ = S,
                    cmd(A, {unary, bgs_ctx:headers(Ctx), Enc, Frame,
                            #{status => ok, trailers => bgs_ctx:trailers(Ctx)}}),
                    done;
                {error, _} = E -> E
            end;
        {error, _} = E -> E
    end.

%% 第一个拦截器在最外层
chain(Interceptors, Info, Final) ->
    lists:foldr(fun(I, Next) -> fun(X, C) -> I(X, C, Info, Next) end end, Final, Interceptors).

info(#{entry := #{service := Svc, method := M, path := P, input_stream := IS, output_stream := OS}}) ->
    #{service => Svc, method => M, path => P, input_stream => IS, output_stream => OS}.

cmd(#{conn := Conn, sid := Sid} = A, Cmd0) ->
    %% ORCA（designs/orca.md）：结束命令里加上负载报告的 trailer
    Cmd = case Cmd0 of
              {finish, E} -> {finish, bgs_orca:add_trailer(maps:get(orca, A, undefined), E)};
              {unary, Md, Enc, Frame, E} -> {unary, Md, Enc, Frame, bgs_orca:add_trailer(maps:get(orca, A, undefined), E)}
          end,
    Conn ! {{Conn, Sid}, {bgs, Cmd}},
    ok.
