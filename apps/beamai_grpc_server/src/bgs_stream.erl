-module(bgs_stream).
-moduledoc """
`cowboy_stream` 处理器（grpc-server.md §1、§3），跑在 cowboy 的 HTTP/2 连接进程里，每个流
一份状态。只做轻量的事：校验请求头、拆帧、转发、把 handler 发来的命令换成 cowboy 命令。

- 校验（`init/3`）：非 POST → 405；content-type 不是 gRPC → 415；缺 `te: trailers` → HTTP 400
  + Trailers-Only（internal）；subtype 没有编解码器、路径不存在、方法没实现 → unimplemented；
  头太大 / timeout 非法 / 编码不支持 → `bg_headers:parse_request/2` 的结果；`auth` 失败；
  已过 deadline → deadline_exceeded。失败都用 Trailers-Only 回（HTTP 状态 200，405 / 415 / 400 除外）。
- 接收背压：拆出的完整消息直接发给 handler；handler 每取一条回一个 ack。已转发未取走的字节
  不超过阈值时，每收一段 DATA 就用 `{flow, N}` 补回窗口；超过就扣着，等 ack 再补——对端被
  HTTP/2 流控顶住。半条消息留在拆帧缓冲里的字节照常补窗口（否则大消息会卡死）。
  窗口大小（`max_recv_window`）与阈值（`max_pending`）是 server 选项，缺省各 1 MiB。
- 发送背压：handler 的每条消息都要等确认；cowboy 发来 `{alarm, stream_buffer_full |
  connection_buffer_full, on}` 时暂停确认，`off` 时补上（与 `cowboy_stream_h` 相同）。
- 结束：已发过响应头就发 trailers，否则 Trailers-Only；随后 `stop`（请求方向还没结束时
  cowboy 回 RST_STREAM NO_ERROR）。deadline 到期杀掉 handler、回 deadline_exceeded；
  `terminate/3` 时调用还没结束（客户端 RST_STREAM、连接断开）就取消 handler。
- 消息大小上限：server 级的 `max_recv_message_size` / `max_send_message_size` 可以给一张表，
  按方法（`:path`）或服务名覆盖（见 `beamai_grpc_server` 的选项表）。
""".
-behaviour(cowboy_stream).

-export([init/3, data/4, info/3, terminate/3, early_error/5]).

-define(INITIAL_FLOW, 1048576).
-define(PENDING_LIMIT, 1048576).

-spec init(cowboy_stream:streamid(), cowboy_req:req(), cowboy:opts()) -> {cowboy_stream:commands(), map()}.
init(Sid, Req, #{beamai_grpc_server := Config}) ->
    case check(Req, Config) of
        {reject, Cmds} -> {Cmds, #{finished => true}};
        {ok, Entry, Codec, Parsed} -> start(Sid, Req, Config, Entry, Codec, Parsed)
    end.

check(#{method := Method} = Req, Config) when Method =/= <<"POST">> ->
    _ = Req, _ = Config,
    {reject, [{response, 405, #{<<"allow">> => <<"POST">>}, <<>>}, stop]};
check(#{headers := Hs, path := Path} = Req, #{registry := Reg} = Config) ->
    case bg_headers:parse_content_type(maps:get(<<"content-type">>, Hs, undefined)) of
        error -> {reject, [{response, 415, #{}, <<>>}, stop]};
        {ok, Sub} ->
            case maps:get(<<"te">>, Hs, undefined) of
                <<"trailers">> ->
                    case bg_codec:lookup(Sub) of
                        error -> reject(Sub, unimplemented, ["unsupported content-type subtype ", Sub]);
                        {ok, Codec} -> check_path(Req, Config, Sub, Codec, bgs_registry:lookup(Path, Reg))
                    end;
                _ ->
                    {reject, [{response, 400, to_map(bg_headers:trailers_only(
                                                       Sub, bg_error:new(internal, "missing \"te: trailers\" header"))),
                               <<>>}, stop]}
            end
    end.

check_path(_Req, _Config, Sub, _Codec, error) ->
    reject(Sub, unimplemented, "unknown service or method");
check_path(_Req, _Config, Sub, _Codec, {ok, #{implemented := false, path := P}}) ->
    reject(Sub, unimplemented, ["method ", P, " is not implemented"]);
check_path(#{headers := Hs} = Req, Config, Sub, Codec, {ok, Entry}) ->
    case bg_headers:parse_request(maps:to_list(Hs), #{max_header_size => maps:get(max_header_size, Config)}) of
        {error, {http, 415}} -> {reject, [{response, 415, #{}, <<>>}, stop]};
        {error, E, Extra} -> {reject, trailers_only(Sub, E, Extra)};
        {ok, Parsed} ->
            case auth(Config, Req) of
                ok ->
                    case bg_timeout:remaining(maps:get(deadline, Parsed)) of
                        0 -> reject(Sub, deadline_exceeded, "deadline exceeded");
                        _ -> {ok, Entry, Codec, Parsed}
                    end;
                {error, #{status := _} = E} -> {reject, trailers_only(Sub, E, [])}
            end
    end.

auth(#{auth := undefined}, _Req) -> ok;
auth(#{auth := F}, #{peer := Peer, headers := Hs}) -> F(Peer, Hs).

reject(Sub, Status, Msg) -> {reject, trailers_only(Sub, bg_error:new(Status, Msg), [])}.

trailers_only(Sub, E, Extra) ->
    [{response, 200, to_map(bg_headers:trailers_only(Sub, E, Extra)), <<>>}, stop].

start(Sid, Req, Config, Entry, Codec, Parsed) ->
    #{name := Server, compression := Prefs, handler_shutdown := Shutdown} = Config,
    #{service := Svc, method := Method, path := Path, input_stream := IS, output_stream := OS} = Entry,
    #{subtype := Sub, encoding := ReqEnc, accept_encoding := Accept, deadline := Deadline,
      metadata := Md, user_agent := UA} = Parsed,
    Peer = maps:get(peer, Req),
    Meta = #{server => Server, service => Svc, method => Method, peer => Peer},
    T0 = bg_telemetry:start(bg_telemetry:server_rpc(), Meta),
    Ref = make_ref(),
    Ctx = #{deadline => Deadline, metadata => Md, peer => Peer, cert => maps:get(cert, Req, undefined),
            method => #{service => Svc, method => Method, path => Path, input_stream => IS, output_stream => OS},
            server => Server, services => maps:get(services, Config), user_agent => UA,
            resp_headers => [], resp_trailers => [],
            compression => response_encoding(Prefs, Accept), accept => Accept, ref => Ref},
    Args = #{conn => self(), sid => Sid, ref => Ref, entry => Entry, ctx => Ctx, codec => Codec,
             max_send => max_send(Config, Entry), t0 => T0, meta => Meta,
             unary_interceptors => maps:get(unary_interceptors, Config),
             stream_interceptors => maps:get(stream_interceptors, Config)},
    Pid = proc_lib:spawn_link(bgs_handler, run, [Args]),
    Timer = case bg_timeout:remaining(Deadline) of
                infinity -> undefined;
                Ms -> erlang:send_after(Ms, self(), {{self(), Sid}, {bgs, deadline}})
            end,
    St = #{handler => Pid, ref => Ref, sub => Sub, accept => Accept,
           frame => bg_frame:new(#{max_recv => max_recv(Config, Entry), encoding => ReqEnc, flags => true}),
           pending => 0, withheld => 0, headers_sent => false, finished => false, trailers_md => [],
           pending_limit => maps:get(max_pending, Config, ?PENDING_LIMIT),
           alarms => [], acks_owed => 0, timer => Timer, t0 => T0, meta => Meta},
    {[{spawn, Pid, Shutdown}, {flow, maps:get(max_recv_window, Config, ?INITIAL_FLOW)}], St}.

%%--------------------------------------------------------------------
%% 消息大小上限：整数，或者按方法 / 服务覆盖的表

%% 接收消息大小上限
max_recv(#{max_recv := Opt}, Entry) ->
    case limit(Opt, Entry) of
        undefined -> bg_frame:default_max_recv();
        V -> V
    end.

%% 发送消息大小上限
max_send(#{max_send := Opt}, Entry) ->
    case limit(Opt, Entry) of
        undefined -> infinity;
        V -> V
    end.

%% 表里先按方法路径找，再按服务名找，都没有就用 `default`
limit(Opt, #{path := Path, service := Svc}) when is_map(Opt) ->
    case maps:find(Path, Opt) of
        {ok, V} -> V;
        error ->
            case maps:find(Svc, Opt) of
                {ok, V} -> V;
                error -> maps:get(default, Opt, undefined)
            end
    end;
limit(Opt, _Entry) ->
    Opt.

%% 服务端偏好顺序里第一个客户端接受的算法
response_encoding([], _Accept) -> <<"identity">>;
response_encoding([Alg | Rest], Accept) ->
    case bg_compress:choose(Alg, Accept) of
        <<"identity">> -> response_encoding(Rest, Accept);
        A -> A
    end.

%%--------------------------------------------------------------------

-spec data(cowboy_stream:streamid(), cowboy_stream:fin(), binary(), map()) -> {cowboy_stream:commands(), map()}.
data(_Sid, _IsFin, _Data, #{finished := true} = St) -> {[], St};
data(_Sid, IsFin, Data, #{frame := F0, handler := Pid, ref := Ref, pending := P0, withheld := W0} = St) ->
    Limit = maps:get(pending_limit, St, ?PENDING_LIMIT),
    case bg_frame:push(Data, F0) of
        {ok, Msgs, F1} ->
            [Pid ! {bgs, Ref, {msg, M, C}} || {C, M} <- Msgs],
            P1 = P0 + lists:sum([byte_size(M) || {_, M} <- Msgs]),
            Size = byte_size(Data),
            {Flow, W1} = if
                             IsFin =:= fin; Size =:= 0 -> {[], W0};
                             P1 > Limit -> {[], W0 + Size};
                             true -> {[{flow, Size}], W0}
                         end,
            St1 = St#{frame := F1, pending := P1, withheld := W1},
            case IsFin of
                nofin -> {Flow, St1};
                fin ->
                    case bg_frame:finish(F1) of
                        ok -> Pid ! {bgs, Ref, eos}, {Flow, St1};
                        {error, E} -> fail(E, St1)
                    end
            end;
        {error, E} -> fail(E, St)
    end.

%% 协议层面的错误：结束调用并停掉 handler
fail(E, #{handler := Pid} = St) ->
    exit(Pid, kill),
    finish(E, St).

%%--------------------------------------------------------------------

-spec info(cowboy_stream:streamid(), any(), map()) -> {cowboy_stream:commands(), map()}.
%% 调用已结束（含 init 里就拒绝了的流，那种状态里只有 finished）：handler 的余下消息、
%% 告警、退出信号都不用管了
info(_Sid, _Msg, #{finished := true} = St) ->
    {[], St};
info(_Sid, {bgs, {ack, N}}, #{pending := P0, withheld := W} = St) ->
    P = max(0, P0 - N),
    case P =< maps:get(pending_limit, St, ?PENDING_LIMIT) andalso W > 0 of
        true -> {[{flow, W}], St#{pending := P, withheld := 0}};
        false -> {[], St#{pending := P}}
    end;
info(_Sid, {bgs, {headers, Md, Enc}}, St) ->
    headers(Md, Enc, St);
info(_Sid, {bgs, {send, Frame, Enc}}, St0) ->
    {H, St} = headers([], Enc, St0),
    {H ++ [{data, nofin, Frame}], ack(St)};
info(_Sid, {bgs, {trailers, Md}}, St) ->
    {[], St#{trailers_md := Md}};
info(_Sid, {bgs, {finish, E}}, St) ->
    finish(E, St);
info(_Sid, {bgs, {unary, Md, Enc, Frame, E}}, St0) ->
    {H, St1} = headers(Md, Enc, St0),
    {Fin, St} = finish(E, St1),
    {H ++ [{data, nofin, Frame} | Fin], St};
info(_Sid, {bgs, deadline}, #{handler := Pid} = St) ->
    exit(Pid, kill),
    finish(bg_error:new(deadline_exceeded, "deadline exceeded"), St#{timer := undefined});
info(_Sid, {alarm, Name, on}, #{alarms := As} = St) ->
    {[], St#{alarms := lists:usort([Name | As])}};
info(_Sid, {alarm, Name, off}, #{alarms := As} = St) ->
    {[], flush_acks(St#{alarms := As -- [Name]})};
info(_Sid, {'EXIT', Pid, normal}, #{handler := Pid} = St) ->
    finish(bg_error:new(internal, "handler exited without completing the call"), St);
info(_Sid, {'EXIT', Pid, _Reason}, #{handler := Pid} = St) ->
    finish(bg_error:new(unknown, "unexpected error in handler"), St);
info(_Sid, _Other, St) ->
    {[], St}.

headers(_Md, _Enc, #{headers_sent := true} = St) -> {[], St};
headers(Md, Enc, St0) ->
    %% 固定的头（content-type / grpc-encoding / grpc-accept-encoding）每个流算一次
    St = case St0 of
             #{resp_fixed := {E, _}} when E =:= Enc -> St0;
             _ -> St0#{resp_fixed => {Enc, fixed_headers(St0, Enc)}}
         end,
    {_, Fixed} = maps:get(resp_fixed, St),
    H = Fixed ++ bg_metadata:to_headers(Md),
    {[{headers, 200, to_map(H)}], St#{headers_sent := true}}.

fixed_headers(#{sub := Sub}, Enc) ->
    bg_headers:response_headers(#{subtype => Sub, encoding => Enc, metadata => []}).

ack(#{alarms := [], handler := Pid, ref := Ref} = St) ->
    Pid ! {bgs, Ref, send_ack},
    St;
ack(#{acks_owed := N} = St) ->
    St#{acks_owed := N + 1}.

flush_acks(#{alarms := [], acks_owed := N, handler := Pid, ref := Ref} = St) when N > 0 ->
    [Pid ! {bgs, Ref, send_ack} || _ <- lists:seq(1, N)],
    St#{acks_owed := 0};
flush_acks(St) -> St.

finish(E0, #{headers_sent := Sent, sub := Sub, trailers_md := TMd, timer := Timer, t0 := T0, meta := Meta} = St) ->
    E = E0#{trailers => TMd ++ maps:get(trailers, E0, [])},
    _ = Timer =/= undefined andalso erlang:cancel_timer(Timer),
    bg_telemetry:stop(bg_telemetry:server_rpc(), T0, Meta#{status => maps:get(status, E)}),
    Cmds = case Sent of
               true -> [{trailers, to_map(bg_headers:trailers(E))}];
               false -> [{response, 200, to_map(bg_headers:trailers_only(Sub, E)), <<>>}]
           end,
    {Cmds ++ [stop], St#{finished := true, timer := undefined}}.

%%--------------------------------------------------------------------

-spec terminate(cowboy_stream:streamid(), cowboy_stream:reason(), map()) -> ok.
terminate(_Sid, _Reason, #{finished := true}) -> ok;
terminate(_Sid, _Reason, #{handler := Pid, ref := Ref, timer := Timer, t0 := T0, meta := Meta}) ->
    _ = Timer =/= undefined andalso erlang:cancel_timer(Timer),
    Pid ! {bgs, Ref, cancel},
    exit(Pid, {shutdown, cancelled}),
    bg_telemetry:stop(bg_telemetry:server_rpc(), T0, Meta#{status => cancelled}),
    ok;
terminate(_Sid, _Reason, _St) -> ok.

-spec early_error(cowboy_stream:streamid(), cowboy_stream:reason(), cowboy_stream:partial_req(),
                  Resp, cowboy:opts()) -> Resp when Resp :: cowboy_stream:resp_command().
early_error(_Sid, _Reason, _PartialReq, Resp, _Opts) -> Resp.

%% cowboy 的头是 map：重复键按规范允许的方式用逗号合并（-bin 的接收方会按逗号拆开）
to_map(Hs) ->
    lists:foldl(fun({K, V}, M) ->
                        maps:update_with(K, fun(V0) -> <<V0/binary, ", ", V/binary>> end, V, M)
                end, #{}, Hs).
