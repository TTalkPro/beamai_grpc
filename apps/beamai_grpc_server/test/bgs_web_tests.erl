-module(bgs_web_tests).
-moduledoc """
`bgs_web` 的单元测试：content-type 解析、trailers 帧、text 模式的 base64 增量编解码。
""".

-include_lib("stdlib/include/assert.hrl").
-include_lib("eunit/include/eunit.hrl").

%%--------------------------------------------------------------------
%% content-type

content_type_test() ->
    ?assertEqual({ok, #{subtype => <<"proto">>, mode => binary}},
                 bgs_web:content_type(<<"application/grpc-web+proto">>)),
    ?assertEqual({ok, #{subtype => <<"proto">>, mode => binary}},
                 bgs_web:content_type(<<"application/grpc-web">>)),
    ?assertEqual({ok, #{subtype => <<"json">>, mode => binary}},
                 bgs_web:content_type(<<"application/grpc-web+json">>)),
    ?assertEqual({ok, #{subtype => <<"proto">>, mode => text}},
                 bgs_web:content_type(<<"application/grpc-web-text">>)),
    ?assertEqual({ok, #{subtype => <<"proto">>, mode => text}},
                 bgs_web:content_type(<<"application/grpc-web-text+proto">>)),
    %% 大小写与参数
    ?assertEqual({ok, #{subtype => <<"proto">>, mode => binary}},
                 bgs_web:content_type(<<"Application/Grpc-Web+Proto; charset=utf-8">>)),
    ?assertEqual(error, bgs_web:content_type(<<"application/grpc">>)),
    ?assertEqual(error, bgs_web:content_type(undefined)).

%%--------------------------------------------------------------------
%% trailers 帧

trailer_frame_test() ->
    Frame = bgs_web:trailer_frame([{<<"grpc-status">>, <<"0">>},
                                    {<<"X-Count">>, <<"3">>}]),
    <<16#80, Len:32/big, Rest/binary>> = Frame,
    ?assertEqual(28, Len),
    ?assertEqual(<<"grpc-status: 0\r\nx-count: 3\r\n">>, Rest).

%%--------------------------------------------------------------------
%% text 模式的 base64

encode_decode_test() ->
    Data = <<0, 3, 0, 0, 0, 1, 2, 3>>,
    %% 每帧单独编码、自带 padding，收到就能解（不会有字节留到下一帧）
    Chunk = bgs_web:encode_text(Data),
    ?assertEqual(base64:encode(Data), Chunk),
    ?assertEqual({ok, Data, #{buf => <<>>}}, bgs_web:decode(Chunk, #{buf => <<>>})).

%% 几帧各自编码后拼在一起（中间夹着 padding）也能连续解开
encode_frames_concat_test() ->
    Body = <<(bgs_web:encode_text(<<1>>))/binary, (bgs_web:encode_text(<<2, 3>>))/binary,
             (bgs_web:encode_text(<<4, 5, 6, 7>>))/binary>>,
    {ok, D, St} = bgs_web:decode(Body, #{buf => <<>>}),
    ?assertEqual({ok, <<>>}, bgs_web:decode_finish(St)),
    ?assertEqual(<<1, 2, 3, 4, 5, 6, 7>>, D).

%% 不合法的 base64 返回错误，不抛异常
decode_invalid_test() ->
    ?assertEqual({error, bad_base64}, bgs_web:decode(<<"!!!!">>, #{buf => <<>>})),
    {ok, <<>>, St} = bgs_web:decode(<<"Q">>, #{buf => <<>>}),
    ?assertEqual({error, bad_base64}, bgs_web:decode_finish(St)),
    {ok, <<>>, St2} = bgs_web:decode(<<"QQ">>, #{buf => <<>>}),
    ?assertEqual({ok, <<"A">>}, bgs_web:decode_finish(St2)).

%% 浏览器的传输层头不进 metadata
request_headers_test() ->
    Hs = [{<<"content-type">>, <<"application/grpc-web-text">>}, {<<"origin">>, <<"http://x">>},
          {<<"sec-fetch-mode">>, <<"cors">>}, {<<"accept">>, <<"*/*">>}, {<<"x-grpc-web">>, <<"1">>},
          {<<"x-user-agent">>, <<"grpc-web-javascript/0.1">>}, {<<"custom-header-1">>, <<"v">>}],
    ?assertEqual([{<<"content-type">>, bg_headers:content_type(<<"proto">>)},
                  {<<"x-user-agent">>, <<"grpc-web-javascript/0.1">>}, {<<"custom-header-1">>, <<"v">>}],
                 bgs_web:request_headers(Hs, <<"proto">>)).

%% 解码：分组落在两段之间
decode_split_test() ->
    Bin = <<0, 3, 0, 0, 0, 1, 2, 3>>,
    B64 = base64:encode(Bin),
    <<A:4/binary, B/binary>> = B64,
    {ok, D1, St1} = bgs_web:decode(A, #{buf => <<>>}),
    ?assertEqual(<<0, 3, 0>>, D1),
    {ok, D2, St2} = bgs_web:decode(B, St1),
    ?assertEqual(<<0, 0, 1, 2, 3>>, D2),
    ?assertEqual(<<>>, maps:get(buf, St2)).

%% 段里带空白（客户端可能换行）
decode_whitespace_test() ->
    Bin = <<"hello, grpc-web">>,
    B64 = base64:encode(Bin),
    <<A:8/binary, B/binary>> = B64,
    {ok, D, _} = bgs_web:decode(<<A/binary, "\r\n", B/binary>>, #{buf => <<>>}),
    ?assertEqual(Bin, D).

%% 客户端分段带填充也能解开（每个分段各自是一个 base64 实体）
decode_padded_chunks_test() ->
    {ok, D1, St1} = bgs_web:decode(base64:encode(<<"ab">>), #{buf => <<>>}),
    ?assertEqual(<<"ab">>, D1),
    {ok, D2, _} = bgs_web:decode(base64:encode(<<"cd">>), St1),
    ?assertEqual(<<"cd">>, D2).
