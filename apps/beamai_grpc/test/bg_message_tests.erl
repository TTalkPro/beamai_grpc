-module(bg_message_tests).
-include_lib("eunit/include/eunit.hrl").

%% PROTOCOL-HTTP2.md：%x20-24 / %x26-7E 原样，其余 %XX（§9.2）
encode_test() ->
    [?assertEqual(Want, bg_message:encode(In))
     || {In, Want} <- [{<<"hello world">>, <<"hello world">>},
                       {<<"%">>, <<"%25">>},
                       {<<"100% sure">>, <<"100%25 sure">>},
                       {<<"a\nb">>, <<"a%0Ab">>},
                       {<<0>>, <<"%00">>},
                       {<<16#7F>>, <<"%7F">>},
                       {<<"~ !$&">>, <<"~ !$&">>},
                       {<<"日本"/utf8>>, <<"%E6%97%A5%E6%9C%AC">>},
                       {"日本", <<"%E6%97%A5%E6%9C%AC">>},
                       {<<>>, <<>>}]].

decode_test() ->
    [?assertEqual(Want, bg_message:decode(In))
     || {In, Want} <- [{<<"hello">>, <<"hello">>},
                       {<<"%25">>, <<"%">>},
                       {<<"%e6%97%a5">>, <<"日"/utf8>>},
                       {<<"%E6%97%A5">>, <<"日"/utf8>>},
                       %% 非法序列原样保留，合法部分照常解码（MUST NOT error）
                       {<<"%zz">>, <<"%zz">>},
                       {<<"a%41%zz%4">>, <<"aA%zz%4">>},
                       {<<"abc%">>, <<"abc%">>},
                       {<<"%%41">>, <<"%A">>}]].

roundtrip_test() ->
    All = list_to_binary(lists:seq(0, 255)),
    ?assertEqual(All, bg_message:decode(bg_message:encode(All))).
