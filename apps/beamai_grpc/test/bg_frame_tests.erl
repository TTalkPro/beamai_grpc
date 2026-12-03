-module(bg_frame_tests).
-include_lib("eunit/include/eunit.hrl").

frame(Msg) -> {ok, F} = bg_frame:encode(Msg), iolist_to_binary(F).

encode_test() ->
    ?assertEqual(<<0, 0, 0, 0, 3, "abc">>, frame(<<"abc">>)),
    ?assertEqual(<<0, 0, 0, 0, 0>>, frame(<<>>)),
    {ok, Z} = bg_frame:encode(<<"abcabcabc">>, #{compress => <<"gzip">>}),
    <<1, Len:32, Payload/binary>> = iolist_to_binary(Z),
    ?assertEqual(Len, byte_size(Payload)),
    ?assertEqual(<<"abcabcabc">>, zlib:gunzip(Payload)),
    {ok, Id} = bg_frame:encode(<<"x">>, #{compress => <<"identity">>}),
    ?assertEqual(<<0, 0, 0, 0, 1, "x">>, iolist_to_binary(Id)).

max_send_test() ->
    ?assertMatch({error, #{status := resource_exhausted}}, bg_frame:encode(<<"abcd">>, #{max_send => 3})),
    ?assertMatch({ok, _}, bg_frame:encode(<<"abc">>, #{max_send => 3})).

push_test() ->
    Bin = <<(frame(<<"one">>))/binary, (frame(<<>>))/binary, (frame(<<"three">>))/binary>>,
    %% 一次喂完
    {ok, Msgs, St} = bg_frame:push(Bin, bg_frame:new()),
    ?assertEqual([<<"one">>, <<>>, <<"three">>], Msgs),
    ?assertEqual(ok, bg_frame:finish(St)),
    %% 逐字节喂
    {Got, St2} = lists:foldl(fun(B, {Acc, S}) -> {ok, Ms, S1} = bg_frame:push(<<B>>, S), {Acc ++ Ms, S1} end,
                             {[], bg_frame:new()}, binary_to_list(Bin)),
    ?assertEqual([<<"one">>, <<>>, <<"three">>], Got),
    ?assertEqual(ok, bg_frame:finish(St2)).

large_in_chunks_test() ->
    Msg = crypto:strong_rand_bytes(300000),
    F = frame(Msg),
    Chunks = [binary:part(F, I, min(16384, byte_size(F) - I)) || I <- lists:seq(0, byte_size(F) - 1, 16384)],
    {Got, St} = lists:foldl(fun(C, {Acc, S}) -> {ok, Ms, S1} = bg_frame:push(C, S), {Acc ++ Ms, S1} end,
                            {[], bg_frame:new()}, Chunks),
    ?assertEqual([Msg], Got),
    ?assertEqual(ok, bg_frame:finish(St)).

%% 读到头部就检查长度，不等数据（§9.7）
max_recv_early_test() ->
    St = bg_frame:new(#{max_recv => 1024}),
    ?assertMatch({error, #{status := resource_exhausted}}, bg_frame:push(<<0, 0, 0, 4, 1>>, St)),
    %% 正好等于上限可以
    ?assertMatch({ok, [_], _}, bg_frame:push(frame(binary:copy(<<"a">>, 1024)), St)),
    %% 缺省 4 MiB
    ?assertEqual(4194304, bg_frame:default_max_recv()),
    ?assertMatch({error, #{status := resource_exhausted}}, bg_frame:push(<<0, 4194305:32>>, bg_frame:new())),
    ?assertMatch({ok, [], _}, bg_frame:push(<<0, 4194304:32>>, bg_frame:new())),
    ?assertMatch({ok, [], _}, bg_frame:push(<<0, 4194305:32>>, bg_frame:new(#{max_recv => infinity}))).

flags_test() ->
    %% 压缩标志 1 但没协商 grpc-encoding
    ?assertMatch({error, #{status := internal}}, bg_frame:push(<<1, 0, 0, 0, 1, "x">>, bg_frame:new())),
    ?assertMatch({error, #{status := internal}}, bg_frame:push(<<2, 0, 0, 0, 1, "x">>, bg_frame:new())),
    %% 协商了 gzip：标志 0 / 1 都可以
    St = bg_frame:new(#{encoding => <<"gzip">>}),
    {ok, Z} = bg_frame:encode(<<"hello">>, #{compress => <<"gzip">>}),
    ?assertMatch({ok, [<<"hello">>, <<"plain">>], _},
                 bg_frame:push(<<(iolist_to_binary(Z))/binary, (frame(<<"plain">>))/binary>>, St)),
    %% 压缩数据坏了
    ?assertMatch({error, #{status := internal}}, bg_frame:push(<<1, 0, 0, 0, 3, "bad">>, St)).

decompressed_limit_test() ->
    Big = binary:copy(<<0>>, 10 * 1024 * 1024),
    {ok, Z} = bg_frame:encode(Big, #{compress => <<"gzip">>}),
    St = bg_frame:new(#{encoding => <<"gzip">>, max_recv => 1024 * 1024}),
    ?assertMatch({error, #{status := resource_exhausted}}, bg_frame:push(iolist_to_binary(Z), St)).

finish_test() ->
    {ok, [], St} = bg_frame:push(<<0, 0, 0>>, bg_frame:new()),
    ?assertMatch({error, #{status := internal}}, bg_frame:finish(St)),
    {ok, [], St2} = bg_frame:push(<<0, 0, 0, 0, 5, "ab">>, bg_frame:new()),
    ?assertMatch({error, #{status := internal}}, bg_frame:finish(St2)),
    ?assertEqual(ok, bg_frame:finish(bg_frame:new())).

%% flags：给出每条消息的压缩标志（服务端用来实现 interop 的 expect_compressed）
compressed_flags_test() ->
    {ok, Z} = bg_frame:encode(<<"zipped">>, #{compress => <<"gzip">>}),
    Bin = <<(frame(<<"plain">>))/binary, (iolist_to_binary(Z))/binary>>,
    {ok, Msgs, _} = bg_frame:push(Bin, bg_frame:new(#{encoding => <<"gzip">>, flags => true})),
    ?assertEqual([{false, <<"plain">>}, {true, <<"zipped">>}], Msgs),
    %% 分块到达也一样
    <<A:7/binary, B/binary>> = Bin,
    {ok, M1, St} = bg_frame:push(A, bg_frame:new(#{encoding => <<"gzip">>, flags => true})),
    {ok, M2, _} = bg_frame:push(B, St),
    ?assertEqual(Msgs, M1 ++ M2),
    %% 缺省不带标志
    {ok, [<<"plain">>, <<"zipped">>], _} = bg_frame:push(Bin, bg_frame:new(#{encoding => <<"gzip">>})).
