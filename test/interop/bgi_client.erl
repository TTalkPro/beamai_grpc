-module(bgi_client).
-moduledoc """
gRPC 互通测试的客户端（M11-03）：按 grpc/doc/interop-test-descriptions.md 的 "Client" 一节实现
M11-04 列出的用例。

    erl -pa ... -s bgi_client main -extra --server_host=localhost --server_port=10000 --test_case=all

`--test_case` 是用例名或 `all`；全部通过退出码 0，否则 1。
""".

-export([main/0, run/3, cases/0]).
-export([empty_unary/1, large_unary/1, client_compressed_unary/1, server_compressed_unary/1,
         client_streaming/1, client_compressed_streaming/1, server_streaming/1,
         server_compressed_streaming/1, ping_pong/1, empty_stream/1, timeout_on_sleeping_server/1,
         cancel_after_begin/1, cancel_after_first_response/1, status_code_and_message/1,
         special_status_message/1, custom_metadata/1, unimplemented_method/1, unimplemented_service/1]).

-define(SVC, <<"grpc.testing.TestService">>).
-define(PB, grpc_testing_test_pb).

cases() ->
    [empty_unary, large_unary, client_compressed_unary, server_compressed_unary, client_streaming,
     client_compressed_streaming, server_streaming, server_compressed_streaming, ping_pong, empty_stream,
     timeout_on_sleeping_server, cancel_after_begin, cancel_after_first_response, status_code_and_message,
     special_status_message, custom_metadata, unimplemented_method, unimplemented_service].

main() ->
    Host = arg("server_host", "localhost"),
    Port = list_to_integer(arg("server_port", "10000")),
    Cases = case arg("test_case", "all") of
                "all" -> cases();
                C -> [list_to_atom(C)]
            end,
    Results = run(Host, Port, Cases),
    [io:format("~-30s ~ts~n", [C, case R of ok -> "PASS"; _ -> io_lib:format("FAIL ~0tP", [R, 12]) end])
     || {C, R} <- Results],
    halt(case [x || {_, R} <- Results, R =/= ok] of [] -> 0; _ -> 1 end).

arg(Name, Default) ->
    Prefix = "--" ++ Name ++ "=",
    case [lists:nthtail(length(Prefix), A) || A <- init:get_plain_arguments(), lists:prefix(Prefix, A)] of
        [V | _] -> V;
        [] -> Default
    end.

run(Host, Port, Cases) ->
    {ok, _} = application:ensure_all_started(beamai_grpc_client),
    {ok, _} = beamai_grpc_client:start_channel(bgi, {Host, Port}, #{}),
    try
        [{C, try ?MODULE:C(bgi) of
                 ok -> ok;
                 Other -> {fail, Other}
             catch
                 Class:Reason:St -> {fail, {Class, Reason, hd(St)}}
             end} || C <- Cases]
    after
        beamai_grpc_client:stop_channel(bgi)
    end.

%%--------------------------------------------------------------------

empty_unary(Ch) ->
    {ok, Resp, _} = unary(Ch, <<"EmptyCall">>, #{}, #{}),
    expect(#{}, Resp).

large_unary(Ch) ->
    {ok, #{payload := P}, _} = unary(Ch, <<"UnaryCall">>, simple(314159, 271828), #{}),
    expect_payload(314159, P).

client_compressed_unary(Ch) ->
    %% 探测：声明期望压缩但没压缩 → INVALID_ARGUMENT
    Probe = (simple(314159, 271828))#{expect_compressed => #{value => true}},
    {error, #{status := invalid_argument}} = unary(Ch, <<"UnaryCall">>, Probe, #{compression => identity}),
    {ok, #{payload := P1}, _} = unary(Ch, <<"UnaryCall">>, Probe, #{compression => <<"gzip">>}),
    ok = expect_payload(314159, P1),
    Plain = (simple(314159, 271828))#{expect_compressed => #{value => false}},
    {ok, #{payload := P2}, _} = unary(Ch, <<"UnaryCall">>, Plain, #{compression => identity}),
    expect_payload(314159, P2).

server_compressed_unary(Ch) ->
    [begin
         Req = (simple(314159, 271828))#{response_compressed => #{value => C}},
         {ok, #{payload := P}, _} = unary(Ch, <<"UnaryCall">>, Req, #{}),
         ok = expect_payload(314159, P)
     end || C <- [true, false]],
    ok.

client_streaming(Ch) ->
    {ok, S} = stream(Ch, <<"StreamingInputCall">>, #{}),
    [ok = bgc:send(S, #{payload => payload(N)}) || N <- [27182, 8, 1828, 45904]],
    ok = bgc:close_send(S),
    {ok, [Resp], _} = bgc:recv_all(S, 10000),
    expect(#{aggregated_payload_size => 74922}, Resp).

client_compressed_streaming(Ch) ->
    true = probe_streaming(Ch),
    {ok, S} = stream(Ch, <<"StreamingInputCall">>, #{compression => <<"gzip">>}),
    ok = bgc:send(S, #{payload => payload(27182), expect_compressed => #{value => true}}),
    ok = bgc:send(S, #{payload => payload(45904), expect_compressed => #{value => false}}, #{compress => false}),
    ok = bgc:close_send(S),
    {ok, [Resp], _} = bgc:recv_all(S, 10000),
    expect(#{aggregated_payload_size => 73086}, Resp).

probe_streaming(Ch) ->
    {ok, Probe} = stream(Ch, <<"StreamingInputCall">>, #{compression => <<"gzip">>}),
    ok = send_ignore_closed(Probe, #{payload => payload(27182), expect_compressed => #{value => true}},
                            #{compress => false}),
    {error, #{status := invalid_argument}} = bgc:recv_all(Probe, 10000),
    true.

server_streaming(Ch) ->
    Sizes = [31415, 9, 2653, 58979],
    {ok, S} = stream(Ch, <<"StreamingOutputCall">>, #{}),
    ok = bgc:send(S, #{response_parameters => [#{size => N} || N <- Sizes]}),
    ok = bgc:close_send(S),
    {ok, Resps, _} = bgc:recv_all(S, 10000),
    expect(Sizes, [byte_size(B) || #{payload := #{body := B}} <- Resps]).

server_compressed_streaming(Ch) ->
    {ok, S} = stream(Ch, <<"StreamingOutputCall">>, #{}),
    ok = bgc:send(S, #{response_parameters => [#{size => 31415, compressed => #{value => true}},
                                               #{size => 92653, compressed => #{value => false}}]}),
    ok = bgc:close_send(S),
    {ok, Resps, _} = bgc:recv_all(S, 10000),
    expect([31415, 92653], [byte_size(B) || #{payload := #{body := B}} <- Resps]).

ping_pong(Ch) ->
    {ok, S} = stream(Ch, <<"FullDuplexCall">>, #{}),
    [begin
         ok = bgc:send(S, #{response_parameters => [#{size => Out}], payload => payload(In)}),
         {ok, #{payload := P}} = recv(S),
         ok = expect_payload(Out, P)
     end || {Out, In} <- [{31415, 27182}, {9, 8}, {2653, 1828}, {58979, 45904}]],
    ok = bgc:close_send(S),
    {ok, [], _} = bgc:recv_all(S, 10000),
    ok.

empty_stream(Ch) ->
    {ok, S} = stream(Ch, <<"FullDuplexCall">>, #{}),
    ok = bgc:close_send(S),
    {ok, [], _} = bgc:recv_all(S, 10000),
    ok.

%% 1 ms 的 deadline 可能在开流时就已经到了（开流本身返回 deadline_exceeded），规范只要求调用以
%% DEADLINE_EXCEEDED 结束
timeout_on_sleeping_server(Ch) ->
    case stream(Ch, <<"FullDuplexCall">>, #{timeout => 1}) of
        {error, #{status := deadline_exceeded}} -> ok;
        {ok, S} ->
            _ = bgc:send(S, #{payload => payload(27182)}),
            {error, #{status := deadline_exceeded}} = bgc:recv_all(S, 10000),
            ok
    end.

cancel_after_begin(Ch) ->
    {ok, S} = stream(Ch, <<"StreamingInputCall">>, #{}),
    ok = bgc:cancel(S),
    {error, #{status := cancelled}} = bgc:recv_all(S, 10000),
    ok.

cancel_after_first_response(Ch) ->
    {ok, S} = stream(Ch, <<"FullDuplexCall">>, #{}),
    ok = bgc:send(S, #{response_parameters => [#{size => 31415}], payload => payload(27182)}),
    {ok, #{payload := _}} = recv(S),
    ok = bgc:cancel(S),
    {error, #{status := cancelled}} = bgc:recv_all(S, 10000),
    ok.

status_code_and_message(Ch) -> status_echo(Ch, <<"test status message">>).

special_status_message(Ch) ->
    status_echo(Ch, unicode:characters_to_binary("\t\ntest with whitespace\r\nand Unicode BMP ☺ and non-BMP 😈\t\n")).

status_echo(Ch, Msg) ->
    St = #{code => 2, message => Msg},
    {error, #{status := unknown, message := Msg}} = unary(Ch, <<"UnaryCall">>, #{response_status => St}, #{}),
    {ok, S} = stream(Ch, <<"FullDuplexCall">>, #{}),
    ok = bgc:send(S, #{response_status => St}),
    ok = bgc:close_send(S),
    {error, #{status := unknown, message := Msg}} = bgc:recv_all(S, 10000),
    ok.

-define(INITIAL, {<<"x-grpc-test-echo-initial">>, <<"test_initial_metadata_value">>}).
-define(TRAILING, {<<"x-grpc-test-echo-trailing-bin">>, <<16#ab, 16#ab, 16#ab>>}).

custom_metadata(Ch) ->
    Md = #{metadata => [?INITIAL, ?TRAILING]},
    {ok, #{payload := P}, #{headers := H, trailers := T}} = unary(Ch, <<"UnaryCall">>, simple(314159, 271828), Md),
    ok = expect_payload(314159, P),
    ok = has(?INITIAL, H),
    ok = has(?TRAILING, T),
    {ok, S} = stream(Ch, <<"FullDuplexCall">>, Md),
    ok = bgc:send(S, #{response_parameters => [#{size => 314159}], payload => payload(271828)}),
    ok = bgc:close_send(S),
    {ok, H2} = bgc:headers(S, 10000),
    ok = has(?INITIAL, H2),
    {ok, [#{payload := P2}], T2} = bgc:recv_all(S, 10000),
    ok = expect_payload(314159, P2),
    has(?TRAILING, T2).

unimplemented_method(Ch) ->
    {error, #{status := unimplemented}} = unary(Ch, <<"UnimplementedCall">>, #{}, #{}),
    ok.

unimplemented_service(Ch) ->
    Def = #{service => <<"grpc.testing.UnimplementedService">>, name => <<"UnimplementedCall">>,
            path => <<"/grpc.testing.UnimplementedService/UnimplementedCall">>,
            input => 'grpc.testing.Empty', output => 'grpc.testing.Empty',
            input_stream => false, output_stream => false, pb_module => ?PB},
    {error, #{status := unimplemented}} = bgc:unary(Ch, Def, #{}, #{timeout => 10000}),
    ok.

%%--------------------------------------------------------------------

method(Name) ->
    #{methods := Ms} = ?PB:service(?SVC),
    [M] = [M#{service => ?SVC, pb_module => ?PB} || #{name := N} = M <- Ms, N =:= Name],
    M.

unary(Ch, Name, Req, Opts) -> bgc:unary(Ch, method(Name), Req, maps:merge(#{timeout => 10000}, Opts)).

stream(Ch, Name, Opts) -> bgc:stream(Ch, method(Name), maps:merge(#{timeout => 10000}, Opts)).

recv(S) ->
    case bgc:recv(S, 10000) of
        {headers, _} -> recv(S);
        R -> R
    end.

%% 服务端可能在读完这条之前就结束了流
send_ignore_closed(S, Msg, Opts) ->
    case bgc:send(S, Msg, Opts) of
        ok -> bgc:close_send(S);
        {error, _} -> ok
    end.

simple(RespSize, ReqSize) ->
    #{response_type => 'COMPRESSABLE', response_size => RespSize, payload => payload(ReqSize)}.

payload(N) -> #{type => 'COMPRESSABLE', body => <<0:(N * 8)>>}.

expect_payload(N, #{body := B}) -> expect(<<0:(N * 8)>>, B);
expect_payload(N, P) -> {payload, N, P}.

expect(X, X) -> ok;
expect(Want, Got) -> {expected, Want, got, Got}.

has({K, V}, Md) ->
    case lists:member({K, V}, Md) of
        true -> ok;
        false -> {missing, K, V, Md}
    end.
