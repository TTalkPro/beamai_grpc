-module(bgi_server).
-moduledoc """
gRPC 互通测试的服务端（M11-03）：`grpc.testing.TestService`，行为按
grpc/doc/interop-test-descriptions.md 的 "Server" 一节。`UnimplementedCall` 故意不实现。

    erl -pa ... -s bgi_server main -extra --port=10000 [--compression=none]

`--compression=none`：服务端不主动压缩（缺省 gzip，响应没指定压不压缩时按客户端接受的来；基准用 none，
与 grpcbox 同条件）。

- payload 都是 COMPRESSABLE 的全零字节；
- `response_status` 非零时以那个状态结束（unary / FullDuplex / StreamingOutput）；
- `x-grpc-test-echo-initial` 原样回在响应头，`x-grpc-test-echo-trailing-bin` 回在 trailers；
- `expect_compressed`：请求消息的压缩标志与期望不符回 INVALID_ARGUMENT；
- `response_compressed` / `ResponseParameters.compressed`：这条响应压不压缩（响应用 gzip，
  客户端没说接受 gzip 时退回 identity）。
""".

-export([main/0, start/1, start/2]).
-export([empty_call/2, unary_call/2, cacheable_unary_call/2, streaming_output_call/2,
         streaming_input_call/1, full_duplex_call/1, half_duplex_call/1]).

main() ->
    Port = list_to_integer(arg("port", "10000")),
    Comp = case arg("compression", "gzip") of "none" -> []; Alg -> [list_to_binary(Alg)] end,
    {ok, _} = start(Port, Comp),
    io:format("bgi_server listening on ~b~n", [Port]),
    receive stop -> ok end.

arg(Name, Default) ->
    Prefix = "--" ++ Name ++ "=",
    case [lists:nthtail(length(Prefix), A) || A <- init:get_plain_arguments(), lists:prefix(Prefix, A)] of
        [V | _] -> V;
        [] -> Default
    end.

start(Port) -> start(Port, [<<"gzip">>]).

start(Port, Compression) ->
    {ok, _} = application:ensure_all_started(beamai_grpc_server),
    beamai_grpc_server:start(bgi_server, #{port => Port, compression => Compression,
                                           services => #{<<"grpc.testing.TestService">> =>
                                                             #{module => ?MODULE, pb => grpc_testing_test_pb}}}).

%%--------------------------------------------------------------------

empty_call(_Req, Ctx) -> {ok, #{}, echo_md(Ctx)}.

cacheable_unary_call(Req, Ctx) -> unary_call(Req, Ctx).

unary_call(Req, Ctx0) ->
    Ctx = echo_md(Ctx0),
    case check_compressed(Req, bgs_ctx:request_compressed(Ctx)) of
        ok ->
            case status(Req) of
                ok ->
                    Comp = case flag(response_compressed, Req) of true -> <<"gzip">>; false -> identity end,
                    {ok, #{payload => payload(maps:get(response_size, Req, 0))},
                     bgs_ctx:set_compression(Ctx, Comp)};
                Err -> Err
            end;
        Err -> Err
    end.

streaming_output_call(Req, S0) ->
    S = echo_md_stream(S0),
    case respond(S, Req) of
        ok -> status(Req);
        Err -> Err
    end.

streaming_input_call(S) -> input_loop(S, 0).

input_loop(S, Sum) ->
    case bgs_stream_ref:recv(S) of
        {ok, Req, S1} ->
            case check_compressed(Req, bgs_stream_ref:last_compressed(S1)) of
                ok -> input_loop(S1, Sum + byte_size(maps:get(body, maps:get(payload, Req, #{}), <<>>)));
                Err -> Err
            end;
        eos -> {ok, #{aggregated_payload_size => Sum}, S};
        {error, _} = E -> E
    end.

full_duplex_call(S0) -> duplex_loop(echo_md_stream(S0)).

duplex_loop(S) ->
    case bgs_stream_ref:recv(S) of
        {ok, Req, S1} ->
            case status(Req) of
                ok ->
                    case respond(S1, Req) of
                        ok -> duplex_loop(S1);
                        Err -> Err
                    end;
                Err -> Err
            end;
        eos -> ok;
        {error, _} = E -> E
    end.

half_duplex_call(S0) ->
    S = echo_md_stream(S0),
    case collect(S, []) of
        {ok, Reqs} ->
            lists:foldl(fun(R, ok) -> respond(S, R); (_, Err) -> Err end, ok, Reqs);
        Err -> Err
    end.

collect(S, Acc) ->
    case bgs_stream_ref:recv(S) of
        {ok, Req, S1} -> collect(S1, [Req | Acc]);
        eos -> {ok, lists:reverse(Acc)};
        {error, _} = E -> E
    end.

%%--------------------------------------------------------------------

respond(S, Req) ->
    lists:foldl(fun(P, ok) ->
                        _ = case maps:get(interval_us, P, 0) of
                                0 -> ok;
                                Us -> timer:sleep(max(1, Us div 1000))
                            end,
                        bgs_stream_ref:send(S, #{payload => payload(maps:get(size, P, 0))},
                                            #{compress => flag(compressed, P)});
                   (_, Err) -> Err
                end, ok, maps:get(response_parameters, Req, [])).

payload(N) -> #{type => 'COMPRESSABLE', body => <<0:(N * 8)>>}.

flag(Key, M) -> maps:get(value, maps:get(Key, M, #{}), false).

check_compressed(Req, Compressed) ->
    case maps:is_key(expect_compressed, Req) andalso flag(expect_compressed, Req) =/= Compressed of
        true -> {error, bg_error:new(invalid_argument, "compressed flag does not match expect_compressed")};
        false -> ok
    end.

status(#{response_status := #{code := Code} = St}) when Code =/= 0 ->
    {error, bg_error:new(bg_status:from_int(Code), maps:get(message, St, <<>>))};
status(_) -> ok.

-define(ECHO_INITIAL, <<"x-grpc-test-echo-initial">>).
-define(ECHO_TRAILING, <<"x-grpc-test-echo-trailing-bin">>).

echo_md(Ctx) ->
    Md = bgs_ctx:metadata(Ctx),
    Ctx1 = case lists:keyfind(?ECHO_INITIAL, 1, Md) of
               {_, V} -> bgs_ctx:set_headers(Ctx, [{?ECHO_INITIAL, V}]);
               false -> Ctx
           end,
    case lists:keyfind(?ECHO_TRAILING, 1, Md) of
        {_, T} -> bgs_ctx:set_trailers(Ctx1, [{?ECHO_TRAILING, T}]);
        false -> Ctx1
    end.

%% 流式：响应头要在第一条消息前发；响应用 gzip（每条再按 compressed 决定压不压）
echo_md_stream(S0) ->
    S = bgs_stream_ref:set_compression(S0, <<"gzip">>),
    Md = bgs_ctx:metadata(bgs_stream_ref:ctx(S)),
    S1 = case lists:keyfind(?ECHO_TRAILING, 1, Md) of
             {_, T} -> bgs_stream_ref:set_trailers(S, [{?ECHO_TRAILING, T}]);
             false -> S
         end,
    case lists:keyfind(?ECHO_INITIAL, 1, Md) of
        {_, V} -> ok = bgs_stream_ref:send_headers(S1, [{?ECHO_INITIAL, V}]);
        false -> ok
    end,
    S1.
