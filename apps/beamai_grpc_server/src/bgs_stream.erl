-module(bgs_stream).
-moduledoc """
`cowboy_stream` 处理器（grpc-server.md §1、§3），跑在 cowboy 的 HTTP/2 连接进程里，每个流
一份状态。只做轻量的事：校验请求头、拆帧、转发、把 handler 发来的命令换成 cowboy 命令。

- 校验（`init/3`）：非 POST → 405；content-type 不是 gRPC → 415；缺 `te: trailers` → HTTP 400
  + Trailers-Only（internal）；subtype 没有编解码器、路径不存在、方法没实现 → unimplemented；
  头太大 / timeout 非法 / 编码不支持 → `bg_headers:parse_request/2` 的结果；`auth` 失败；
  已过 deadline → deadline_exceeded。失败都用 Trailers-Only 回（HTTP 状态 200，405 / 415 / 400 除外）。
- grpc-web（PROTOCOL-WEB.md，server 选项 `grpc_web` 打开）：content-type 是
  `application/grpc-web[+proto]` / `application/grpc-web-text[+proto]` 时按 grpc-web 处理——
  不要求 `te: trailers`，状态放在响应体最后一个帧（首字节最高位为 1）里，
  text 模式的整个 body 做 base64。HTTP/1.1 只接受 grpc-web（原生 gRPC 只能跑 HTTP/2）。
- 接收背压：拆出的完整消息直接发给 handler；handler 每取一条回一个 ack。已转发未取走的字节
  不超过阈值时，每收一段 DATA 就用 `{flow, N}` 补回窗口；超过就扣着，等 ack 再补——对端被
  HTTP/2 流控顶住。半条消息留在拆帧缓冲里的字节照常补窗口（否则大消息会卡死）。
  窗口大小（`max_recv_window`）与阈值（`max_pending`）是 server 选项，缺省各 1 MiB。
- 发送背压：handler 的每条消息都要等确认；cowboy 发来 `{alarm, stream_buffer_full |
  connection_buffer_full, on}` 时暂停确认，`off` 时补上（与 `cowboy_stream_h` 相同）。
- 结束：已发过响应头就发 trailers，否则 Trailers-Only；随后 `stop`（请求方向还没结束时
  cowboy 回 RST_STREAM NO_ERROR）。deadline 到期杀掉 handler、回 deadline_exceeded；
  `terminate/3` 时调用还没结束（客户端 RST_STREAM、连接断开）就取消 handler。
- binary logging（designs/binlog.md）：server 选项 `binary_log` 选中的方法，在开始调用、每条请求 / 响应、
  半关闭、响应头、结束、取消时写 `GrpcLogEntry`（`bg_binlog`）。init 里就被拒绝的请求不记。
- channelz（designs/channelz.md）：server 的调用计数（Config 里的 `cz_calls`）与连接的流 / 消息计数；
  连接在第一个流到来时登记（`bg_channelz`，拥有者是连接进程），计数器放在连接进程的进程字典里。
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
        {ok, Entry, Codec, Parsed, Web} -> start(Sid, Req, Config, Entry, Codec, Parsed, Web)
    end.

check(#{method := <<"OPTIONS">>, headers := Hs}, Config) ->
    %% 浏览器的 CORS 预检
    case Config of
        #{grpc_web := #{cors := Origin}} when is_binary(Origin) ->
            Cors = bgs_web:cors_headers(Origin, maps:get(<<"access-control-request-headers">>, Hs, undefined)),
            {reject, [{response, 204, to_map(Cors), <<>>}, stop]};
        _ -> reject_405(Config)
    end;
check(#{method := Method}, Config) when Method =/= <<"POST">> ->
    reject_405(Config);
check(#{headers := Hs, path := Path} = Req, Config) ->
    CT = maps:get(<<"content-type">>, Hs, undefined),
    case bg_headers:parse_content_type(CT) of
        {ok, Sub} -> grpc_check(Req, Config, Hs, Path, Sub, undefined);
        error ->
            case bgs_web:content_type(CT) of
                {ok, Web} ->
                    case grpc_web_enabled(Config) of
                        true -> grpc_check(Req, Config, Hs, Path, maps:get(subtype, Web), Web);
                        false -> reject_415(Config)
                    end;
                error -> reject_415(Config)
            end
    end.

grpc_web_enabled(Config) -> maps:get(grpc_web, Config, false) =/= false.

grpc_check(Req, Config, Hs, Path, Sub, Web) ->
    case {Web, cowboy_req:version(Req)} of
        %% 原生 gRPC 只能跑 HTTP/2；HTTP/1.1 是为 grpc-web 开的
        {undefined, 'HTTP/1.1'} -> reject_415(Config);
        {undefined, 'HTTP/1.0'} -> reject_415(Config);
        _ ->
            case {Web, maps:get(<<"te">>, Hs, undefined)} of
                {undefined, <<"trailers">>} -> codec_check(Req, Config, Hs, Path, Sub, Web);
                {undefined, _} ->
                    {reject, [{response, 400, to_map(bg_headers:trailers_only(
                                                       Sub, bg_error:new(internal, "missing \"te: trailers\" header"))),
                               <<>>}, stop]};
                {_, _} -> codec_check(Req, Config, Hs, Path, Sub, Web)
            end
    end.

codec_check(Req, Config, _Hs, Path, Sub, Web) ->
    case bg_codec:lookup(Sub) of
        error -> reject(Sub, Web, Config, unimplemented, ["unsupported content-type subtype ", Sub]);
        {ok, Codec} ->
            check_path(Req, Config, Sub, Web, Codec,
                       bgs_registry:lookup(Path, maps:get(registry, Config)))
    end.

check_path(_Req, Config, Sub, Web, _Codec, error) ->
    reject(Sub, Web, Config, unimplemented, "unknown service or method");
check_path(_Req, Config, Sub, Web, _Codec, {ok, #{implemented := false, path := P}}) ->
    reject(Sub, Web, Config, unimplemented, ["method ", P, " is not implemented"]);
check_path(#{headers := Hs} = Req, Config, Sub, Web, Codec, {ok, Entry}) ->
    Hs1 = case Web of
              undefined -> maps:to_list(Hs);
              _ -> bgs_web:request_headers(maps:to_list(Hs), Sub)
          end,
    case bg_headers:parse_request(Hs1, #{max_header_size => maps:get(max_header_size, Config)}) of
        {error, {http, 415}} -> reject_415(Config);
        {error, E, Extra} -> {reject, trailers_only(Sub, Web, Config, E, Extra)};
        {ok, Parsed} ->
            case auth(Config, Req) of
                ok ->
                    case bg_timeout:remaining(maps:get(deadline, Parsed)) of
                        0 -> reject(Sub, Web, Config, deadline_exceeded, "deadline exceeded");
                        _ -> {ok, Entry, Codec, Parsed, Web}
                    end;
                {error, #{status := _} = E} -> {reject, trailers_only(Sub, Web, Config, E, [])}
            end
    end.

auth(#{auth := undefined}, _Req) -> ok;
auth(#{auth := F}, #{peer := Peer, headers := Hs}) -> F(Peer, Hs).

reject(Sub, Web, Config, Status, Msg) -> {reject, trailers_only(Sub, Web, Config, bg_error:new(Status, Msg), [])}.

trailers_only(Sub, undefined, _Config, E, Extra) ->
    [{response, 200, to_map(bg_headers:trailers_only(Sub, E, Extra)), <<>>}, stop];
trailers_only(_Sub, Web, Config, E, Extra) ->
    [web_trailers_only(Web, E, Extra ++ cors_headers(Config)), stop].

%% grpc-web 的 Trailers-Only：状态在 body 里唯一的帧中
web_trailers_only(Web, E, Extra) ->
    Frame = bgs_web:trailer_frame(bg_headers:trailers(E)),
    Body = case maps:get(mode, Web) of
               text -> bgs_web:encode_text(Frame);
               binary -> Frame
           end,
    Hs = bgs_web:response_headers(Web, <<"identity">>) ++ Extra,
    Hs1 = [{<<"content-length">>, integer_to_binary(byte_size(Body))} | Hs],
    {response, 200, to_map(Hs1), Body}.

%% 415 / 405 也带上 CORS 头（配置了的话），浏览器才能看到状态而不是网络错误
reject_415(Config) ->
    {reject, [{response, 415, to_map([{<<"content-length">>, <<"0">>} | cors_headers(Config)]), <<>>}, stop]}.

reject_405(Config) ->
    {reject, [{response, 405, to_map([{<<"allow">>, <<"POST">>} | cors_headers(Config)]), <<>>}, stop]}.

start(Sid, Req, Config, Entry, Codec, Parsed, Web) ->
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
             stream_interceptors => maps:get(stream_interceptors, Config),
             orca => maps:get(orca, Config, undefined)},
    Pid = proc_lib:spawn_link(bgs_handler, run, [Args]),
    Calls = maps:get(cz_calls, Config),
    bg_channelz:call_started(Calls),
    Sock = cz_socket(Server, Req),
    counters:add(Sock, 1, 1),
    counters:put(Sock, 6, bg_channelz:now_ns()),
    BL = bg_binlog:client_header(bg_binlog:new_call(maps:get(binary_log, Config, undefined), server, Path),
                                 Md, Path, authority(Req), bg_timeout:remaining(Deadline), Peer),
    Timer = case bg_timeout:remaining(Deadline) of
                infinity -> undefined;
                Ms -> erlang:send_after(Ms, self(), {{self(), Sid}, {bgs, deadline}})
            end,
    St = #{handler => Pid, ref => Ref, sub => Sub, accept => Accept,
           frame => bg_frame:new(#{max_recv => max_recv(Config, Entry), encoding => ReqEnc, flags => true}),
           pending => 0, withheld => 0, headers_sent => false, finished => false, trailers_md => [],
           web => Web, web_dec => #{buf => <<>>},
           cors => cors_headers(Config),
           pending_limit => maps:get(max_pending, Config, ?PENDING_LIMIT),
           alarms => [], acks_owed => 0, timer => Timer, t0 => T0, meta => Meta, binlog => BL,
           cz_calls => Calls, cz_sock => Sock},
    {[{spawn, Pid, Shutdown}, {flow, maps:get(max_recv_window, Config, ?INITIAL_FLOW)}], St}.

%% CORS 头（浏览器用）：server 选项 `grpc_web => #{cors => Origin}` 打开
cors_headers(#{grpc_web := #{cors := Origin}}) when is_binary(Origin) ->
    bgs_web:cors_headers(Origin);
cors_headers(_Config) -> [].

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
data(_Sid, IsFin, Data, St0) ->
    case web_decode(Data, IsFin, St0) of
        {ok, Raw, Dec, St} -> data1(IsFin, Raw, Dec, St);
        {error, bad_base64} -> fail(bg_error:new(internal, "invalid base64 in grpc-web-text request body"), St0)
    end.

data1(IsFin, Raw, Dec, St) ->
    #{frame := F0, handler := Pid, ref := Ref, pending := P0, withheld := W0} = St,
    Limit = maps:get(pending_limit, St, ?PENDING_LIMIT),
    case bg_frame:push(Dec, F0) of
        {ok, Msgs, F1} ->
            [Pid ! {bgs, Ref, {msg, M, C}} || {C, M} <- Msgs],
            cz_received(Msgs, St),
            St0 = log_msgs(Msgs, IsFin, St),
            P1 = P0 + lists:sum([byte_size(M) || {_, M} <- Msgs]),
            Size = byte_size(Raw),
            {Flow, W1} = if
                             IsFin =:= fin; Size =:= 0 -> {[], W0};
                             P1 > Limit -> {[], W0 + Size};
                             true -> {[{flow, Size}], W0}
                         end,
            St1 = St0#{frame := F1, pending := P1, withheld := W1},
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

%% channelz：连接的计数器（1 streams started、2 succeeded、3 failed、4 messages sent、5 received、
%% 6 最近一次对端开流、7 最近一次发消息、8 最近一次收消息的时间），第一个流到来时登记连接
cz_socket(Server, Req) ->
    case get(bgs_channelz_socket) of
        undefined ->
            C = counters:new(8, [write_concurrency]),
            Parent = persistent_term:get({bgs_channelz, Server}, 0),
            Peer = maps:get(peer, Req, undefined),
            Static = #{local => bg_channelz:address(maps:get(sock, Req, undefined)),
                       remote => bg_channelz:address(Peer),
                       security => case maps:get(cert, Req, undefined) of
                                       undefined -> undefined;
                                       Cert -> #{model => {tls, #{remote_certificate => Cert}}}
                                   end},
            _ = bg_channelz:register(server_socket, Parent, peer_name(Peer),
                                     fun() -> Static#{data => cz_socket_data(C)} end, self()),
            put(bgs_channelz_socket, C),
            C;
        C -> C
    end.

peer_name({Ip, Port}) when is_tuple(Ip) -> io_lib:format("~ts:~b", [inet:ntoa(Ip), Port]);
peer_name(P) -> io_lib:format("~0tp", [P]).

cz_socket_data(C) ->
    D = #{streams_started => counters:get(C, 1), streams_succeeded => counters:get(C, 2),
          streams_failed => counters:get(C, 3), messages_sent => counters:get(C, 4),
          messages_received => counters:get(C, 5)},
    lists:foldl(fun({I, K}, Acc) ->
                        case counters:get(C, I) of
                            0 -> Acc;
                            T -> Acc#{K => bg_channelz:timestamp(T)}
                        end
                end, D, [{6, last_remote_stream_created_timestamp}, {7, last_message_sent_timestamp},
                         {8, last_message_received_timestamp}]).

cz_received([], _St) -> ok;
cz_received(Msgs, #{cz_sock := C}) ->
    counters:add(C, 5, length(Msgs)),
    counters:put(C, 8, bg_channelz:now_ns()).

cz_sent(#{cz_sock := C}) ->
    counters:add(C, 4, 1),
    counters:put(C, 7, bg_channelz:now_ns()).

cz_ended(CallOk, StreamOk, #{cz_calls := Calls, cz_sock := C}) ->
    bg_channelz:call_ended(Calls, CallOk),
    counters:add(C, case StreamOk of true -> 2; false -> 3 end, 1).

%% binary logging：请求消息与半关闭
log_msgs(_Msgs, _IsFin, #{binlog := undefined} = St) -> St;
log_msgs(Msgs, IsFin, #{binlog := BL0} = St) ->
    BL1 = lists:foldl(fun({_, M}, B) -> bg_binlog:message(B, client, M) end, BL0, Msgs),
    BL = case IsFin of
             fin -> bg_binlog:half_close(BL1);
             nofin -> BL1
         end,
    St#{binlog := BL}.

%% 响应消息：从帧里取出，压缩过的先解开（只在记录时做）
log_frame(_Frame, _Enc, #{binlog := undefined} = St) -> St;
log_frame(Frame, Enc, #{binlog := BL} = St) ->
    Payload = case iolist_to_binary(Frame) of
                  <<1, _:32, Data/binary>> ->
                      case bg_compress:decompress(Enc, Data, infinity) of
                          {ok, Raw} -> Raw;
                          {error, _} -> Data
                      end;
                  <<_, _:32, Data/binary>> -> Data
              end,
    St#{binlog := bg_binlog:message(BL, server, Payload)}.

%% grpc-web text 模式：进来的字节是 base64，先解开；请求结束时补齐最后的零头
web_decode(Data, IsFin, #{web := #{mode := text}} = St) ->
    case bgs_web:decode(Data, maps:get(web_dec, St)) of
        {ok, Bytes, Dec} ->
            case IsFin of
                nofin -> {ok, Data, Bytes, St#{web_dec => Dec}};
                fin ->
                    case bgs_web:decode_finish(Dec) of
                        {ok, Tail} -> {ok, Data, <<Bytes/binary, Tail/binary>>, St#{web_dec => Dec}};
                        {error, _} = E -> E
                    end
            end;
        {error, _} = E -> E
    end;
web_decode(Data, _IsFin, St) -> {ok, Data, Data, St}.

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
    cz_sent(St0),
    {H, St} = headers([], Enc, St0),
    {D, St1} = data_cmd(Frame, log_frame(Frame, Enc, St)),
    {H ++ D, ack(St1)};
info(_Sid, {bgs, {trailers, Md}}, St) ->
    {[], St#{trailers_md := Md}};
info(_Sid, {bgs, {finish, E}}, St) ->
    finish(E, St);
info(_Sid, {bgs, {unary, Md, Enc, Frame, E}}, St0) ->
    cz_sent(St0),
    {H, St1} = headers(Md, Enc, St0),
    {D, St2} = data_cmd(Frame, log_frame(Frame, Enc, St1)),
    {Fin, St} = finish(E, St2),
    {H ++ D ++ Fin, St};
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
    {[{headers, 200, to_map(H)}], log_header(Md, St#{headers_sent := true})}.

log_header(_Md, #{binlog := undefined} = St) -> St;
log_header(Md, #{binlog := BL} = St) -> St#{binlog := bg_binlog:server_header(BL, Md, undefined)}.

fixed_headers(#{sub := Sub} = St, Enc) ->
    case maps:get(web, St, undefined) of
        undefined -> bg_headers:response_headers(#{subtype => Sub, encoding => Enc, metadata => []});
        Web -> bgs_web:response_headers(Web, Enc) ++ maps:get(cors, St, [])
    end.

%% 发一帧：grpc-web text 模式每帧单独 base64（各自补 padding，浏览器收到就能解）
data_cmd(Frame, #{web := #{mode := text}} = St) -> {[{data, nofin, bgs_web:encode_text(Frame)}], St};
data_cmd(Frame, St) -> {[{data, nofin, Frame}], St}.

%% grpc-web 的 trailers 是响应体最后一帧：HTTP/1.1 需要用 fin 结束分块响应；
%% HTTP/2 上 cowboy 会给这一帧加 END_STREAM。
web_final_cmd(Frame, Web, St) ->
    case maps:get(mode, Web) of
        binary -> {[{data, fin, Frame}], St};
        text -> {[{data, fin, bgs_web:encode_text(Frame)}], St}
    end.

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
    %% 正常结束：发出了带 END_STREAM 的 trailers，socket 上的流算成功（A14），调用按状态算
    cz_ended(maps:get(status, E) =:= ok, true, St),
    {Cmds, St1} = finish_cmds(E, Sent, Sub, log_trailer(E, St)),
    {Cmds ++ [stop], St1#{finished := true, timer := undefined}}.

log_trailer(E, St) ->
    case maps:get(binlog, St, undefined) of
        undefined -> St;
        BL ->
            Msg = unicode:characters_to_binary(maps:get(message, E, <<>>)),
            St#{binlog := bg_binlog:trailer(BL, maps:get(status, E), Msg, bg_error:status_details(E),
                                            maps:get(trailers, E, []), undefined)}
    end.

finish_cmds(E, true, _Sub, St) ->
    case maps:get(web, St, undefined) of
        undefined -> {[{trailers, to_map(bg_headers:trailers(E))}], St};
        Web -> web_final_cmd(bgs_web:trailer_frame(bg_headers:trailers(E)), Web, St)
    end;
finish_cmds(E, false, Sub, St) ->
    case maps:get(web, St, undefined) of
        undefined -> {[{response, 200, to_map(bg_headers:trailers_only(Sub, E)), <<>>}], St};
        Web -> {[web_trailers_only(Web, E, maps:get(cors, St, []))], St}
    end.

%%--------------------------------------------------------------------

-spec terminate(cowboy_stream:streamid(), cowboy_stream:reason(), map()) -> ok.
terminate(_Sid, _Reason, #{finished := true}) -> ok;
terminate(_Sid, _Reason, #{handler := Pid, ref := Ref, timer := Timer, t0 := T0, meta := Meta} = St) ->
    _ = Timer =/= undefined andalso erlang:cancel_timer(Timer),
    _ = bg_binlog:cancel(maps:get(binlog, St, undefined)),
    cz_ended(false, false, St),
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

%% binary logging 的 authority：cowboy 把 :authority 拆成 host / port，拼回 host:port（与客户端记的一致）
authority(#{host := H, port := P}) when is_binary(H), is_integer(P) ->
    <<H/binary, ":", (integer_to_binary(P))/binary>>;
authority(Req) -> maps:get(host, Req, undefined).
