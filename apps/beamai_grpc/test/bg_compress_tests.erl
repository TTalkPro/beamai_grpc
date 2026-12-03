-module(bg_compress_tests).
-moduledoc "压缩（§9.6）。本模块自己也是一个 `bg_compressor`（算法 `x-rev`：把字节倒过来）。".
-include_lib("eunit/include/eunit.hrl").
-behaviour(bg_compressor).

-export([name/0, compress/1, decompress/2]).

name() -> <<"x-rev">>.
compress(D) -> list_to_binary(lists:reverse(binary_to_list(iolist_to_binary(D)))).
decompress(B, _Max) -> {ok, compress(B)}.

data() -> iolist_to_binary(lists:duplicate(1000, <<"hello gRPC ">>)).

roundtrip_test() ->
    [begin
         C = iolist_to_binary(bg_compress:compress(A, data())),
         ?assertEqual({ok, data()}, bg_compress:decompress(A, C, infinity))
     end || A <- [<<"identity">>, <<"gzip">>, <<"deflate">>]],
    %% gzip 是 RFC 1952、deflate 是 zlib 格式（与其他实现互通）
    ?assertEqual(data(), zlib:gunzip(bg_compress:compress(<<"gzip">>, data()))),
    ?assertEqual(data(), zlib:uncompress(bg_compress:compress(<<"deflate">>, data()))).

%% 防压缩炸弹：流式解压，超过上限立刻停
bomb_test() ->
    Big = binary:copy(<<0>>, 50 * 1024 * 1024),
    [begin
         C = iolist_to_binary(bg_compress:compress(A, Big)),
         ?assert(byte_size(C) < 200000),
         ?assertEqual({error, too_large}, bg_compress:decompress(A, C, 1024 * 1024))
     end || A <- [<<"gzip">>, <<"deflate">>]],
    ?assertEqual({error, too_large}, bg_compress:decompress(<<"identity">>, <<"abc">>, 2)).

broken_test() ->
    C = iolist_to_binary(bg_compress:compress(<<"gzip">>, data())),
    ?assertMatch({error, {decompress, _}}, bg_compress:decompress(<<"gzip">>, binary:part(C, 0, 20), infinity)),
    ?assertMatch({error, {decompress, _}}, bg_compress:decompress(<<"gzip">>, <<"not gzip at all">>, infinity)),
    ?assertMatch({error, {decompress, _}}, bg_compress:decompress(<<"deflate">>, <<1, 2, 3>>, infinity)),
    ?assertEqual({error, unsupported}, bg_compress:decompress(<<"snappy">>, <<>>, infinity)),
    ?assertError({bg_compress, {unsupported, <<"snappy">>}}, bg_compress:compress(<<"snappy">>, <<>>)).

custom_test() ->
    ?assertNot(bg_compress:is_supported(<<"x-rev">>)),
    ok = bg_compress:register(?MODULE),
    try
        ?assert(bg_compress:is_supported(<<"x-rev">>)),
        ?assertEqual(<<"identity,gzip,deflate,x-rev">>, bg_compress:accept_header()),
        ?assertEqual(<<"cba">>, iolist_to_binary(bg_compress:compress(<<"x-rev">>, <<"abc">>))),
        ?assertEqual({ok, <<"abc">>}, bg_compress:decompress(<<"x-rev">>, <<"cba">>, 10)),
        %% 自定义算法的产出也受上限约束
        ?assertEqual({error, too_large}, bg_compress:decompress(<<"x-rev">>, <<"cba">>, 2))
    after
        bg_compress:unregister(<<"x-rev">>)
    end,
    ?assertNot(bg_compress:is_supported(<<"x-rev">>)).

%% 名字叫 gzip 的模块不能覆盖内置算法
builtin_name_test() ->
    ok = meck:new(fake_gzip, [non_strict]),
    try
        meck:expect(fake_gzip, name, fun() -> <<"gzip">> end),
        ?assertEqual({error, builtin}, bg_compress:register(fake_gzip))
    after
        meck:unload(fake_gzip)
    end.

negotiate_test() ->
    ?assertEqual([<<"gzip">>, <<"snappy">>, <<"x">>], bg_compress:parse_accept(<<"gzip, snappy ,,x">>)),
    ?assertEqual([], bg_compress:parse_accept(undefined)),
    ?assertEqual(<<"gzip">>, bg_compress:choose(<<"gzip">>, [<<"identity">>, <<"gzip">>])),
    ?assertEqual(<<"identity">>, bg_compress:choose(<<"gzip">>, [<<"identity">>, <<"deflate">>])),
    %% 还不知道对方列表：可以直接用
    ?assertEqual(<<"gzip">>, bg_compress:choose(<<"gzip">>, undefined)),
    ?assertEqual(<<"identity">>, bg_compress:choose(<<"snappy">>, undefined)),
    ?assertEqual(<<"identity">>, bg_compress:choose(identity, [<<"gzip">>])),
    %% 完整名字比对，不做前缀 / 大小写宽松
    ?assertEqual(<<"identity">>, bg_compress:choose(<<"gzip">>, [<<"gzip2">>, <<"GZIP">>])).

%% 算法名不转原子（§9.6）
no_atoms_test() ->
    Name = <<"weird-codec-", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    Before = erlang:system_info(atom_count),
    false = bg_compress:is_supported(Name),
    <<"identity">> = bg_compress:choose(Name, [Name]),
    {error, unsupported} = bg_compress:decompress(Name, <<>>, 1),
    _ = bg_compress:parse_accept(<<Name/binary, ",", Name/binary>>),
    ?assertEqual(Before, erlang:system_info(atom_count)).
