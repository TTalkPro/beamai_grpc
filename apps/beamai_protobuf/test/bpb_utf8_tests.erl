-module(bpb_utf8_tests).
-include_lib("eunit/include/eunit.hrl").

valid_test() ->
    [?assert(bpb_utf8:valid(B)) || B <- [<<>>, <<"hello world, long ascii text">>,
                                          <<"中文"/utf8>>, <<16#10FFFF/utf8>>,
                                          <<"abcdefgh中"/utf8>>]].

invalid_test() ->
    Bad = [<<16#C0, 16#80>>,                 % 过长编码的 NUL
           <<16#E0, 16#80, 16#80>>,          % 过长
           <<16#ED, 16#A0, 16#80>>,          % 代理区 U+D800
           <<16#F4, 16#90, 16#80, 16#80>>,   % > U+10FFFF
           <<16#FF>>,
           <<"abc", 16#E4, 16#B8>>,          % 截断
           <<16#80>>],                       % 孤立续字节
    [?assertNot(bpb_utf8:valid(B)) || B <- Bad].

check_test() ->
    ?assertEqual(<<"ok">>, bpb_utf8:check(<<"ok">>, name)),
    ?assertError({protobuf_decode, invalid_utf8, #{field := name}},
                 bpb_utf8:check(<<16#FF>>, name)).
