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
    {Chunk, St} = bgs_web:encode(Data, #{buf => <<>>}),
    %% 增量编码只在 3 字节边界输出；最后一帧再用 encode_finish/1 补 padding
    ?assertEqual(base64:encode(<<0, 3, 0, 0, 0, 1>>), Chunk),
    ?assertEqual(base64:encode(<<2, 3>>), bgs_web:encode_finish(St)),
    ?assertEqual({<<0, 3, 0, 0, 0, 1>>, #{buf => <<>>}},
                 bgs_web:decode(Chunk, #{buf => <<>>})).

%% 尾巴不足 3 字节时留在状态里，下一段补上
encode_carry_test() ->
    {C1, St1} = bgs_web:encode(<<1, 2>>, #{buf => <<>>}),
    ?assertEqual(<<>>, C1),
    ?assertEqual(<<1, 2>>, maps:get(buf, St1)),
    {C2, St2} = bgs_web:encode(<<3, 4>>, St1),
    ?assertEqual(base64:encode(<<1, 2, 3>>), C2),
    ?assertEqual(base64:encode(<<4>>), bgs_web:encode_finish(St2)),
    ?assertEqual(<<4>>, maps:get(buf, St2)).

%% 解码：分组落在两段之间
decode_split_test() ->
    Bin = <<0, 3, 0, 0, 0, 1, 2, 3>>,
    B64 = base64:encode(Bin),
    <<A:4/binary, B/binary>> = B64,
    {D1, St1} = bgs_web:decode(A, #{buf => <<>>}),
    ?assertEqual(<<0, 3, 0>>, D1),
    {D2, St2} = bgs_web:decode(B, St1),
    ?assertEqual(<<0, 0, 1, 2, 3>>, D2),
    ?assertEqual(<<>>, maps:get(buf, St2)).

%% 段里带空白（客户端可能换行）
decode_whitespace_test() ->
    Bin = <<"hello, grpc-web">>,
    B64 = base64:encode(Bin),
    <<A:8/binary, B/binary>> = B64,
    {D, _} = bgs_web:decode(<<A/binary, "\r\n", B/binary>>, #{buf => <<>>}),
    ?assertEqual(Bin, D).

%% 客户端分段带填充也能解开（每个分段各自是一个 base64 实体）
decode_padded_chunks_test() ->
    {D1, St1} = bgs_web:decode(base64:encode(<<"ab">>), #{buf => <<>>}),
    ?assertEqual(<<"ab">>, D1),
    {D2, _} = bgs_web:decode(base64:encode(<<"cd">>), St1),
    ?assertEqual(<<"cd">>, D2).
