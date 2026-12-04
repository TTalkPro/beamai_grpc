-module(bpc_text_SUITE).
-moduledoc """
文本格式（`bpb_text`）里 conformance 与 `bpc_gpb_SUITE` 的往返性质不覆盖的部分：
输出的确切形状、单行输出、未知字段输出、各种写法、错误原因。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [output_shape, single_line, input_forms, extensions_and_reserved, unknown_fields, any,
     floats, errors].

init_per_suite(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "text"),
    Files = [{"t.proto", <<"syntax = \"proto2\"; package t;
message Sub { optional int32 x = 1; }
message M {
  optional int32 i = 1; optional string s = 2; repeated int32 r = 3; optional Sub sub = 4;
  optional group Data = 5 { optional int32 a = 6; }
  map<string, int32> m = 7; optional double d = 8; optional bytes b = 9;
  enum E { ZERO = 0; ONE = 1; }
  optional E e = 10;
  oneof o { int32 oa = 11; string ob = 12; }
  optional float f = 13;
  reserved \"old\"; reserved 20;
  extensions 100 to 199;
}
extend M { optional int32 ext = 100; repeated string notes = 101; }
">>},
             {"t3.proto", <<"syntax = \"proto3\"; package t3; import \"google/protobuf/any.proto\";
message N { int32 v = 1; google.protobuf.Any any = 2; }
">>}],
    [ok = write(filename:join(Dir, N), S) || {N, S} <- Files],
    [begin
         {ok, Outs} = beamai_protoc:compile_file(filename:join(Dir, N), [{out_erl, Dir}]),
         [begin
              {ok, Mod, Bin} = compile:file(Erl, [binary, return_errors]),
              {module, Mod} = code:load_binary(Mod, Erl, Bin),
              ok = bpb_registry:register(Mod)
          end || #{erl := Erl} <- Outs, Erl =/= none]
     end || {N, _} <- Files],
    Config.

end_per_suite(_Config) -> ok.

write(Path, Src) ->
    ok = filelib:ensure_dir(Path),
    file:write_file(Path, Src).

text(Msg) -> iolist_to_binary(t_pb:to_text(Msg, 't.M')).
parse(T) -> t_pb:from_text(T, 't.M').

err(F) ->
    try F(), no_error
    catch error:{protobuf_text, R, _} -> R
    end.

%%--------------------------------------------------------------------

%% 字段按字段号、每个一行、缩进两格；group 用类型名；map 按键排序；字符串转义
output_shape(_Config) ->
    Msg = #{i => 1, s => <<"a\"b\n", 200>>, r => [1, 2], sub => #{x => 3}, data => #{a => 4},
            m => #{<<"k2">> => 2, <<"k1">> => 1}, e => 'ONE'},
    ?assertEqual(<<"i: 1\n"
                   "s: \"a\\\"b\\n\\310\"\n"
                   "r: 1\n"
                   "r: 2\n"
                   "sub {\n"
                   "  x: 3\n"
                   "}\n"
                   "Data {\n"
                   "  a: 4\n"
                   "}\n"
                   "m {\n"
                   "  key: \"k1\"\n"
                   "  value: 1\n"
                   "}\n"
                   "m {\n"
                   "  key: \"k2\"\n"
                   "  value: 2\n"
                   "}\n"
                   "e: ONE\n">>, text(Msg)),
    ?assertEqual(<<>>, text(#{})).

single_line(_Config) ->
    ?assertEqual(<<"i: 1 sub { x: 3 } oa: 7">>,
                 iolist_to_binary(t_pb:to_text(#{i => 1, sub => #{x => 3}, o => {oa, 7}}, 't.M', [single_line]))).

%% 冒号可省（消息值）、< >、列表、group 小写名、注释、分隔符、相邻字符串拼接、转义
input_forms(_Config) ->
    Expected = parse(<<"i: 1 sub { x: 3 } r: 1 r: 2 data { a: 4 } s: \"ab\"">>),
    [?assertEqual(Expected, parse(T))
     || T <- [<<"i: 1, sub < x: 3 >; r: [1, 2] Data { a: 4 } s: 'a' \"b\"">>,
              <<"# 注释\ni:1 sub:{x:3} r:[1] r:2 Data:<a:4> s:'\\x61\\142'"/utf8>>,
              <<"s: \"\\u0061b\" data { a: 4 } r: [1, 2] sub { x: 0x3 } i: 01">>]],
    ?assertMatch(#{e := 'ONE'}, parse(<<"e: 1">>)),
    ?assertMatch(#{e := 'ONE'}, parse(<<"e: ONE">>)),
    ?assertMatch(#{m := #{<<"a">> := 0, <<"b">> := 2}},
                 parse(<<"m { key: 'a' } m { key: 'b' value: 1 } m { key: 'b' value: 2 }">>)).

extensions_and_reserved(_Config) ->
    Msg = parse(<<"[t.ext]: 5 [ t . notes ]: 'a' [t.notes]: ['b', 'c'] old: { x: [1, {y: 2}] } i: 1">>),
    ?assertEqual(5, bpb_ext:get(Msg, 't.ext')),
    ?assertEqual([<<"a">>, <<"b">>, <<"c">>], bpb_ext:get(Msg, 't.notes')),
    ?assertMatch(#{i := 1}, Msg),
    ?assertEqual(<<"i: 1\n[t.ext]: 5\n[t.notes]: \"a\"\n[t.notes]: \"b\"\n[t.notes]: \"c\"\n">>, text(Msg)).

%% 未知字段缺省不输出；print_unknown 时按字段号输出，能解析成字段的长度前缀值按嵌套消息
unknown_fields(_Config) ->
    Unknown = iolist_to_binary([bpb_unknown:encode_field(50, {varint, 7}),
                                bpb_unknown:encode_field(51, {len, <<8, 9>>}),
                                bpb_unknown:encode_field(52, {len, <<255, 255>>}),
                                bpb_unknown:encode_field(53, {i32, <<1, 0, 0, 0>>})]),
    Msg = t_pb:decode_msg(<<8, 1, Unknown/binary>>, 't.M'),
    ?assertEqual(<<"i: 1\n">>, text(Msg)),
    ?assertEqual(<<"i: 1\n50: 7\n51 {\n  1: 9\n}\n52: \"\\377\\377\"\n53: 0x00000001\n">>,
                 iolist_to_binary(t_pb:to_text(Msg, 't.M', [print_unknown]))).

%% Any 展开写法：类型 URL 的前缀任意，值按类型编码
any(_Config) ->
    #{any := #{type_url := Url, value := V}} =
        t3_pb:from_text(<<"any { [example.com/x/t3.N] { v: 5 } }">>, 't3.N'),
    ?assertEqual(<<"example.com/x/t3.N">>, Url),
    ?assertMatch(#{v := 5}, t3_pb:decode_msg(V, 't3.N')),
    ?assertEqual(unknown_type, err(fun() -> t3_pb:from_text(<<"any { [x.com/t3.Nope] {} }">>, 't3.N') end)),
    ?assertEqual(bad_type_url, err(fun() -> t3_pb:from_text(<<"any { [x.com/%zz/t3.N] {} }">>, 't3.N') end)),
    ?assertEqual(unknown_extension, err(fun() -> t3_pb:from_text(<<"[x.com/t3.N] {}">>, 't3.N') end)).

floats(_Config) ->
    ?assertMatch(#{d := infinity}, parse(<<"d: 1e9999">>)),
    ?assertMatch(#{d := '-infinity'}, parse(<<"d: -Infinity">>)),
    ?assertMatch(#{d := nan}, parse(<<"d: NaN">>)),
    #{d := Z} = parse(<<"d: -1e-99999">>),
    ?assertEqual(<<(-0.0)/float>>, <<Z/float>>),
    ?assertMatch(#{f := infinity}, parse(<<"f: 1e50">>)),
    ?assertMatch(#{f := 0.5}, parse(<<"f: .5f">>)),
    ?assertEqual(<<"d: inf\n">>, text(#{d => infinity})),
    ?assertEqual(<<"d: 0.1\n">>, text(#{d => 0.1})).

errors(_Config) ->
    [?assertEqual(Why, err(fun() -> parse(T) end), T)
     || {T, Why} <- [{<<"i: 1 i: 2">>, duplicate_field},
                     {<<"oa: 1 ob: 'x'">>, oneof_conflict},
                     {<<"nope: 1">>, unknown_field},
                     {<<"i: 2147483648">>, out_of_range},
                     {<<"i: 1.5">>, bad_value},
                     {<<"d: 0x10">>, bad_value},
                     {<<"i 1">>, expected_colon},
                     {<<"i: [1]">>, list_for_singular_field},
                     {<<"r: [1,]">>, bad_value},
                     {<<"i: 1,, s: 'a'">>, unexpected_token},
                     {<<"s: 'abc">>, unterminated_string},
                     {<<"s: 'a\nb'">>, newline_in_string},
                     {<<"s: '\\ud800'">>, bad_escape},
                     {<<"s: '\\300'">>, invalid_utf8},
                     {<<"e: TWO">>, unknown_enum_value},
                     {<<"e: 5">>, unknown_enum_value},
                     {<<"[t.nope]: 1">>, unknown_extension},
                     {<<"sub { x: 1">>, unexpected_eof},
                     {<<"i: 1x">>, bad_number}]].
