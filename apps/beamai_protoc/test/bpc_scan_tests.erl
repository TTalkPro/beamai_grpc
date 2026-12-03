-module(bpc_scan_tests).
-include_lib("eunit/include/eunit.hrl").

toks(Src) ->
    {Toks, _Comments, []} = bpc_scan:string(Src, <<"t.proto">>),
    [strip(T) || T <- Toks].

strip({eof, _}) -> eof;
strip({K, _Pos, V}) -> {K, V}.

errs(Src) ->
    {_, _, Diags} = bpc_scan:string(Src, <<"t.proto">>),
    [{P, M} || #{pos := P, message := M} <- Diags].

basic_test() ->
    ?assertEqual([{ident, <<"message">>}, {ident, <<"Foo">>}, {sym, ${},
                  {ident, <<"int32">>}, {ident, <<"_x1">>}, {sym, $=}, {int, 1},
                  {sym, $;}, {sym, $}}, eof],
                 toks(<<"message Foo { int32 _x1 = 1; }">>)).

numbers_test() ->
    ?assertEqual([{int, 255}, {int, 8}, {int, 0}, {int, 123}, eof],
                 toks(<<"0xFF 010 0 123">>)),
    ?assertEqual([{float, 1.5}, {float, 0.5}, {float, 1.0e5}, {float, 2.0},
                  {float, 1.0e-3}, {float, 3.0e2}, eof],
                 toks(<<"1.5 .5 1e5 2. 1E-3 3.e+2">>)),
    ?assertEqual([{float, infinity}, {float, 0.0}, eof], toks(<<"1e400 1e-400">>)),
    %% 18446744073709551615 不截断
    ?assertEqual([{int, 18446744073709551615}, eof], toks(<<"18446744073709551615">>)),
    %% "-" 是独立符号
    ?assertEqual([{sym, $-}, {int, 5}, {sym, $-}, {ident, <<"inf">>}, eof],
                 toks(<<"-5 -inf">>)).

dot_vs_float_test() ->
    ?assertEqual([{sym, $.}, {ident, <<"foo">>}, {sym, $.}, {ident, <<"Bar">>}, eof],
                 toks(<<".foo.Bar">>)).

number_errors_test() ->
    ?assertMatch([{{1, 1}, <<"Numbers starting with leading zero must be in octal.">>}],
                 errs(<<"08">>)),
    ?assertMatch([{{1, 1}, <<"\"0x\" must be followed by hex digits.">>}], errs(<<"0x">>)),
    ?assertMatch([{{1, 4}, <<"Need space between number and identifier.">>}],
                 errs(<<"123abc">>)),
    ?assertMatch([{{1, 1}, <<"\"e\" must be followed by exponent.">>}], errs(<<"1e">>)).

strings_test() ->
    ?assertEqual([{string, <<"a\"b">>}, {string, <<"it's">>}, eof],
                 toks(<<"\"a\\\"b\" 'it\\'s'">>)),
    ?assertEqual([{string, <<7, 8, 12, 10, 13, 9, 11, $\\, $?>>}, eof],
                 toks(<<"\"\\a\\b\\f\\n\\r\\t\\v\\\\\\?\"">>)),
    %% \x 一到两位、八进制一到三位，产出字节
    ?assertEqual([{string, <<16#41, 16#F, 0, 8#101, 8#12, $3>>}, eof],
                 toks(<<"\"\\x41\\xF\\0\\101\\0123\"">>)),
    %% \u / \U 产出 UTF-8
    ?assertEqual([{string, <<"中"/utf8, 16#1F600/utf8>>}, eof],
                 toks(<<"\"\\u4e2d\\U0001F600\"">>)),
    %% 非 ASCII 原样保留
    ?assertEqual([{string, <<"中文"/utf8>>}, eof], toks(<<"\"中文\""/utf8>>)).

string_errors_test() ->
    ?assertMatch([{{1, 1}, <<"String literals cannot cross line boundaries.">>}],
                 errs(<<"\"abc\nx">>)),
    ?assertMatch([{{1, 1}, <<"Unexpected end of string.">>}], errs(<<"\"abc">>)),
    ?assertMatch([{{1, 2}, <<"Invalid escape sequence in string literal.">>}],
                 errs(<<"\"\\q\"">>)),
    ?assertMatch([{{1, 2}, <<"Expected hex digits for escape sequence.">>}],
                 errs(<<"\"\\xZ\"">>)),
    ?assertMatch([{{1, 2}, <<"Invalid unicode code point in escape sequence.">>}],
                 errs(<<"\"\\uD800\"">>)).

comments_test() ->
    Src = <<"// line one\nfoo /* block\n two */ bar">>,
    {Toks, Comments, []} = bpc_scan:string(Src, <<"t.proto">>),
    ?assertEqual([{ident, <<"foo">>}, {ident, <<"bar">>}, eof], [strip(T) || T <- Toks]),
    ?assertEqual([{comment, {1, 1}, line, <<" line one">>},
                  {comment, {2, 5}, block, <<" block\n two ">>}], Comments),
    %% 位置：bar 在第 3 行
    ?assertMatch([_, {ident, {3, 9}, <<"bar">>}, _], Toks).

comment_errors_test() ->
    ?assertMatch([{{1, 1}, <<"End-of-file inside block comment.">>}], errs(<<"/* never">>)).

positions_test() ->
    {Toks, _, []} = bpc_scan:string(<<"a\n  b\tc">>, <<"t.proto">>),
    ?assertEqual([{ident, {1, 1}, <<"a">>}, {ident, {2, 3}, <<"b">>},
                  {ident, {2, 5}, <<"c">>}, {eof, {2, 6}}], Toks).

bom_test() ->
    ?assertEqual([{ident, <<"x">>}, eof], toks(<<16#EF, 16#BB, 16#BF, "x">>)).

invalid_char_test() ->
    ?assertMatch([{{1, 1}, <<"Invalid character in input: 0x01">>}], errs(<<1, "x">>)),
    %% 非 ASCII 只允许出现在字符串与注释里
    ?assertMatch([_ | _], errs(<<"中"/utf8>>)),
    ?assertEqual([], errs(<<"// 中文\n/* 中 */"/utf8>>)).
