-module(bgs_web_SUITE).
-moduledoc """
grpc-web 服务端（PROTOCOL-WEB.md）。用 httpc 发 HTTP/1.1 请求，验证帧格式、trailers 帧、
text 模式、CORS 与错误处理。proto 在 `init_per_suite` 里生成，实现复用 `bgs_test_impl`
（它只用 map，消息形状与 `bgstest.Msg` 一样）。
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

-define(PROTO, <<"syntax = \"proto3\"; package bgweb;
message Msg { string text = 1; int32 n = 2; bytes blob = 3; }
service Echo {
  rpc Unary(Msg) returns (Msg);
  rpc ServerStream(Msg) returns (stream Msg);
  rpc Unimpl(Msg) returns (Msg);
}
">>).
-define(T, 'bgweb.Msg').

all() -> [unary, unary_text, server_stream, error_status, unimplemented_method,
          http1_native_rejected, cors_headers, cors_preflight, content_type_echo,
          text_error_status, text_server_stream, text_bad_base64, cors_on_reject, cors_preflight_echo].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started([cowboy, gun, telemetry, inets]),
    Dir = ?config(priv_dir, Config),
    ok = file:write_file(filename:join(Dir, "bgweb.proto"), ?PROTO),
    {ok, [#{erl := Erl}]} = beamai_protoc:compile_file(filename:join(Dir, "bgweb.proto"),
                                                       [{out_erl, Dir}, {include_paths, [Dir]}]),
    {ok, Mod, Bin} = compile:file(Erl, [binary, return_errors]),
    {module, Mod} = code:load_binary(Mod, Erl, Bin),
    bpb_registry:register(Mod),
    persistent_term:put({bgs_test, owner}, self()),
    Config.

end_per_suite(_Config) ->
    persistent_term:erase({bgs_test, owner}),
    ok.

init_per_testcase(Case, Config) ->
    persistent_term:put({bgs_test, owner}, self()),
    Opts = maps:merge(#{port => 0,
                         services => #{<<"bgweb.Echo">> => #{module => bgs_test_impl, pb => bgweb_pb}},
                         grpc_web => true},
                      opts(Case)),
    {ok, _} = beamai_grpc_server:start(Case, Opts),
    [{server, Case}, {port, beamai_grpc_server:port(Case)} | Config].

end_per_testcase(Case, _Config) ->
    _ = beamai_grpc_server:stop(Case),
    ok.

opts(cors_headers) -> #{grpc_web => #{cors => <<"http://example.com">>}};
opts(cors_preflight) -> #{grpc_web => #{cors => <<"http://example.com">>}};
opts(cors_on_reject) -> #{grpc_web => #{cors => <<"http://example.com">>}};
opts(cors_preflight_echo) -> #{grpc_web => #{cors => <<"http://example.com">>}};
opts(_) -> #{}.

%%--------------------------------------------------------------------
%% 用例

unary(Config) ->
    Port = ?config(port, Config),
    {200, Hs, Body} = post(Port, "/bgweb.Echo/Unary", <<"application/grpc-web+proto">>,
                           frame(encode(#{text => <<"hi">>}))),
    ?assertEqual(<<"application/grpc-web+proto">>, header(<<"content-type">>, Hs)),
    [{data, Data}, {trailers, Ts}] = frames(Body),
    ?assertEqual(#{text => <<"hi">>, n => 0, blob => <<>>}, decode(Data)),
    ?assertEqual(<<"0">>, maps:get(<<"grpc-status">>, Ts)).

unary_text(Config) ->
    Port = ?config(port, Config),
    {200, Hs, Body} = post(Port, "/bgweb.Echo/Unary", <<"application/grpc-web-text+proto">>,
                           %% 客户端可以不送 padding；服务端在请求结束时补齐
                           base64:encode(frame(encode(#{text => <<"hi">>})), #{padding => false})),
    ?assertEqual(<<"application/grpc-web-text+proto">>, header(<<"content-type">>, Hs)),
    Bin = base64:decode(Body),
    [{data, Data}, {trailers, Ts}] = frames(Bin),
    ?assertEqual(#{text => <<"hi">>, n => 0, blob => <<>>}, decode(Data)),
    ?assertEqual(<<"0">>, maps:get(<<"grpc-status">>, Ts)).

server_stream(Config) ->
    Port = ?config(port, Config),
    {200, _Hs, Body} = post(Port, "/bgweb.Echo/ServerStream", <<"application/grpc-web+proto">>,
                            frame(encode(#{n => 3}))),
    Frames = frames(Body),
    Data = [D || {data, D} <- Frames],
    ?assertEqual(3, length(Data)),
    ?assertEqual(
       [#{text => integer_to_binary(I), n => I, blob => <<>>} || I <- lists:seq(1, 3)],
       [decode(D) || D <- Data]),
    {trailers, Ts} = lists:last(Frames),
    ?assertEqual(<<"0">>, maps:get(<<"grpc-status">>, Ts)),
    ?assertEqual(<<"3">>, maps:get(<<"x-count">>, Ts)).

error_status(Config) ->
    Port = ?config(port, Config),
    {200, _Hs, Body} = post(Port, "/bgweb.Echo/Unary", <<"application/grpc-web+proto">>,
                            frame(encode(#{text => <<"error">>}))),
    [{trailers, Ts}] = frames(Body),
    ?assertEqual(<<"3">>, maps:get(<<"grpc-status">>, Ts)),
    ?assertNotEqual(nomatch, binary:match(maps:get(<<"grpc-message">>, Ts, <<>>), <<"bad text">>)).

unimplemented_method(Config) ->
    Port = ?config(port, Config),
    {200, _Hs, Body} = post(Port, "/bgweb.Echo/Unimpl", <<"application/grpc-web+proto">>,
                            frame(encode(#{text => <<"x">>}))),
    [{trailers, Ts}] = frames(Body),
    ?assertEqual(<<"12">>, maps:get(<<"grpc-status">>, Ts)).

%% HTTP/1.1 上只接受 grpc-web，原生 gRPC 的 content-type 回 415
http1_native_rejected(Config) ->
    Port = ?config(port, Config),
    {415, _Hs, _Body} = post(Port, "/bgweb.Echo/Unary", <<"application/grpc">>,
                             frame(encode(#{text => <<"hi">>}))).

cors_headers(Config) ->
    Port = ?config(port, Config),
    {200, Hs, _Body} = post(Port, "/bgweb.Echo/Unary", <<"application/grpc-web+proto">>,
                            frame(encode(#{text => <<"hi">>}))),
    ?assertEqual(<<"http://example.com">>, header(<<"access-control-allow-origin">>, Hs)).

cors_preflight(Config) ->
    Port = ?config(port, Config),
    {204, Hs, _Body} = options(Port, "/bgweb.Echo/Unary"),
    ?assertEqual(<<"http://example.com">>, header(<<"access-control-allow-origin">>, Hs)),
    ?assertEqual(<<"POST,OPTIONS">>, header(<<"access-control-allow-methods">>, Hs)).

%% content-type 里带参数、大小写混写也要认
content_type_echo(Config) ->
    Port = ?config(port, Config),
    {200, _Hs, Body} = post(Port, "/bgweb.Echo/Unary", <<"Application/Grpc-Web+Proto; charset=utf-8">>,
                            frame(encode(#{text => <<"hi">>}))),
    [{data, _}, {trailers, Ts}] = frames(Body),
    ?assertEqual(<<"0">>, maps:get(<<"grpc-status">>, Ts)).

%% text 模式的 Trailers-Only：状态帧完整（以前最后 1–2 字节丢了）
text_error_status(Config) ->
    Port = ?config(port, Config),
    {200, Hs, Body} = post(Port, "/bgweb.Echo/Unary", <<"application/grpc-web-text">>,
                           base64:encode(frame(encode(#{text => <<"error">>})))),
    Bin = base64:decode(Body),
    ?assertEqual(integer_to_binary(byte_size(Body)), header(<<"content-length">>, Hs)),
    [{trailers, Ts}] = frames(Bin),
    ?assertEqual(<<"3">>, maps:get(<<"grpc-status">>, Ts)).

%% text 模式的流：每帧单独编码（各自 padding），整个 body 就是逐帧编码的拼接
text_server_stream(Config) ->
    Port = ?config(port, Config),
    {200, _Hs, Body} = post(Port, "/bgweb.Echo/ServerStream", <<"application/grpc-web-text">>,
                            base64:encode(frame(encode(#{n => 3})))),
    {ok, Bin, St} = bgs_web:decode(Body, #{buf => <<>>}),
    {ok, <<>>} = bgs_web:decode_finish(St),
    Frames = frames(Bin),
    ?assertEqual(4, length(Frames)),
    Raw = [case F of {data, D} -> frame(D); {trailers, _} -> undefined end || F <- Frames],
    Expected = iolist_to_binary([base64:encode(R) || R <- lists:droplast(Raw)]),
    ?assertEqual(Expected, binary:part(Body, 0, byte_size(Expected))).

%% 不合法的 base64：以 internal 结束，不让流处理器崩
text_bad_base64(Config) ->
    Port = ?config(port, Config),
    {200, _Hs, Body} = post(Port, "/bgweb.Echo/Unary", <<"application/grpc-web-text">>, <<"!!!!">>),
    [{trailers, Ts}] = frames(base64:decode(Body)),
    ?assertEqual(<<"13">>, maps:get(<<"grpc-status">>, Ts)).

%% 在 init 里就拒绝的请求也带 CORS 头（否则浏览器只看到网络错误）
cors_on_reject(Config) ->
    Port = ?config(port, Config),
    {200, Hs, Body} = post(Port, "/bgweb.Echo/Nope", <<"application/grpc-web+proto">>, frame(encode(#{}))),
    ?assertEqual(<<"http://example.com">>, header(<<"access-control-allow-origin">>, Hs)),
    [{trailers, Ts}] = frames(Body),
    ?assertEqual(<<"12">>, maps:get(<<"grpc-status">>, Ts)),
    {415, Hs2, _} = post(Port, "/bgweb.Echo/Unary", <<"text/plain">>, <<>>),
    ?assertEqual(<<"http://example.com">>, header(<<"access-control-allow-origin">>, Hs2)).

%% 预检：请求的头原样允许（自定义 metadata 也能过）
cors_preflight_echo(Config) ->
    Port = ?config(port, Config),
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/bgweb.Echo/Unary",
    {ok, {{_, 204, _}, Hs, _}} =
        httpc:request(options, {Url, [{"access-control-request-headers", "x-grpc-web,custom-header-1"}]}, [], []),
    {204, M, _} = response(204, Hs, []),
    ?assertEqual(<<"x-grpc-web,custom-header-1">>, header(<<"access-control-allow-headers">>, M)).

%%--------------------------------------------------------------------
%% 工具

post(Port, Path, CT, Body) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    {ok, {{_, Status, _}, Hs, Resp}} =
        httpc:request(post, {Url, [], binary_to_list(CT), Body}, [], []),
    response(Status, Hs, Resp).

options(Port, Path) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ Path,
    {ok, {{_, Status, _}, Hs, Resp}} =
        httpc:request(options, {Url, []}, [], []),
    response(Status, Hs, Resp).

response(Status, Hs, Resp) ->
    BinHs = [{iolist_to_binary(K), iolist_to_binary(V)} || {K, V} <- Hs],
    {Status, maps:from_list(BinHs), iolist_to_binary(Resp)}.

header(K, Hs) -> maps:get(K, Hs, undefined).

%% 请求帧：1 字节标志 + 4 字节长度 + 消息
frame(Msg) ->
    <<0, (byte_size(Msg)):32/big, Msg/binary>>.

encode(Msg) ->
    iolist_to_binary(bgweb_pb:encode_msg(Msg, ?T)).

decode(Bin) ->
    bgweb_pb:decode_msg(Bin, ?T).

%% 响应体拆帧：最高位是 1 的是 trailers 帧
frames(Body) -> frames(Body, []).

frames(<<>>, Acc) -> lists:reverse(Acc);
frames(<<16#80, Len:32/big, Rest/binary>>, Acc) ->
    <<Payload:Len/binary, Rest1/binary>> = Rest,
    frames(Rest1, [{trailers, trailers(Payload)} | Acc]);
frames(<<_Flag, Len:32/big, Rest/binary>>, Acc) ->
    <<Payload:Len/binary, Rest1/binary>> = Rest,
    frames(Rest1, [{data, Payload} | Acc]).

trailers(Payload) ->
    maps:from_list([trailer(L) || L <- binary:split(Payload, <<"\r\n">>, [global]), L =/= <<>>]).

trailer(L) ->
    [K, V] = binary:split(L, <<":">>),
    {K, string:trim(V)}.
