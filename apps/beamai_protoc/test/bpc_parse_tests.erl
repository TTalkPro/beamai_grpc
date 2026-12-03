-module(bpc_parse_tests).
-include_lib("eunit/include/eunit.hrl").

parse(Src) -> parse(Src, #{}).

parse(Src, Opts) ->
    case bpc_parse:parse_string(Src, <<"t.proto">>, Opts) of
        {ok, Ast, Warns} -> {ok, Ast, [M || #{message := M} <- Warns]};
        {error, Diags} -> {error, [{P, M} || #{severity := error, pos := P, message := M} <- Diags]}
    end.

ok(Src) -> ok(Src, #{}).
ok(Src, Opts) ->
    {ok, Ast, _} = parse(Src, Opts),
    Ast.

%% 断言只有一条错误，消息包含 Sub，位置为 Pos（Pos 为 any 时不比位置）。
one_error(Src, Pos, Sub) -> one_error(Src, Pos, Sub, #{}).
one_error(Src, Pos, Sub, Opts) ->
    {error, Errs} = parse(Src, Opts),
    ?assertMatch([_], Errs, Errs),
    [{P, M}] = Errs,
    ?assertNotEqual(nomatch, binary:match(M, unicode:characters_to_binary(Sub)), M),
    Pos =:= any orelse ?assertEqual(Pos, P).

%%====================================================================
%% 文件头
%%====================================================================

syntax_test() ->
    ?assertMatch(#{syntax := proto2}, ok(<<"syntax = \"proto2\";">>)),
    ?assertMatch(#{syntax := proto3}, ok(<<"syntax = 'proto3';">>)),
    ?assertMatch(#{syntax := {edition, 2023}}, ok(<<"edition = \"2023\";">>)),
    ?assertMatch(#{syntax := {edition, 2024}}, ok(<<";; edition = \"2024\";">>)).

missing_syntax_warns_test() ->
    {ok, #{syntax := proto2}, [W]} = parse(<<"message A { optional int32 a = 1; }">>),
    ?assertNotEqual(nomatch, binary:match(W, <<"No syntax specified">>)).

bad_syntax_test() ->
    one_error(<<"syntax = \"proto4\";">>, {1, 10}, "Unrecognized syntax identifier \"proto4\""),
    one_error(<<"edition = \"2022\";">>, {1, 11}, "Unknown edition \"2022\""),
    ?assertMatch(#{syntax := {edition, 2026}}, ok(<<"edition = \"2026\";">>, #{})),
    one_error(<<"edition = \"UNSTABLE\";">>, {1, 11}, "later than the maximum supported edition"),
    ?assertMatch(#{syntax := {edition, unstable}},
                 ok(<<"edition = \"UNSTABLE\";">>, #{experimental_editions => true})).

unstable_scalar_table_test() ->
    Src = <<"edition = \"UNSTABLE\";\n"
            "message A { int32 a = 1; uint64 b = 2; varint32 c = 3; zigzag64 d = 4;\n"
            "            fixed32 e = 5; map<int32, string> m = 6; }">>,
    #{defs := [#{body := Body}]} = ok(Src, #{experimental_editions => true}),
    Types = [{N, T} || #{kind := field, name := N, type := T} <- Body],
    ?assertEqual([{<<"a">>, {scalar, sfixed32}}, {<<"b">>, {scalar, fixed64}},
                  {<<"c">>, {scalar, int32}}, {<<"d">>, {scalar, sint64}},
                  {<<"e">>, {named, <<"fixed32">>}},
                  {<<"m">>, {map, {scalar, sfixed32}, {scalar, string}}}], Types),
    %% 2026 及以前照旧
    #{defs := [#{body := [#{type := T26}]}]} = ok(<<"edition = \"2026\"; message A { int32 a = 1; }">>),
    ?assertEqual({scalar, int32}, T26).

package_and_imports_test() ->
    Ast = ok(<<"syntax = \"proto3\";\n"
               "package foo.bar;\n"
               "import \"a.proto\";\n"
               "import public \"b\" \".proto\";\n"
               "import weak \"c.proto\";\n">>),
    ?assertMatch(#{package := #{name := <<"foo.bar">>, pos := {2, 1}}}, Ast),
    ?assertMatch([#{path := <<"a.proto">>, modifier := none},
                  #{path := <<"b.proto">>, modifier := public},
                  #{path := <<"c.proto">>, modifier := weak}], maps:get(imports, Ast)).

import_option_test() ->
    Ast = ok(<<"edition = \"2024\"; import \"a.proto\"; import option \"o.proto\";">>),
    ?assertMatch([#{modifier := none}, #{modifier := option}], maps:get(imports, Ast)),
    one_error(<<"edition = \"2023\"; import option \"o.proto\";">>, {1, 19},
              "option import is only supported in edition 2024"),
    one_error(<<"edition = \"2024\"; import option \"o.proto\"; import \"a.proto\";">>,
              {1, 44}, "imports should precede any option imports"),
    one_error(<<"edition = \"2024\"; import weak \"w.proto\";">>, {1, 19},
              "weak import is not supported in edition 2024").

multiple_package_test() ->
    one_error(<<"syntax = \"proto3\"; package a; package b;">>, {1, 31},
              "Multiple package definitions.").

%%====================================================================
%% message / field
%%====================================================================

proto2_message_test() ->
    Ast = ok(<<"syntax = \"proto2\";\n"
               "message Outer {\n"
               "  required int32 a = 1;\n"
               "  optional .pkg.Other b = 2 [default = -5, deprecated = true];\n"
               "  repeated group Item = 3 { optional string name = 1; }\n"
               "  map<string, Outer> m = 4;\n"
               "  oneof choice { string s = 5; group G = 6 { optional int32 x = 1; } }\n"
               "  extensions 100 to 199, 500 to max [verification = UNVERIFIED];\n"
               "  reserved 10, 20 to 30;\n"
               "  reserved \"foo\", \"bar\";\n"
               "  message Inner { }\n"
               "  enum E { E0 = 0; }\n"
               "  extend Other { optional int32 ext = 101; }\n"
               "  option (my.opt).sub = { a: 1 };\n"
               "  ;\n"
               "}\n">>),
    [#{kind := message, name := <<"Outer">>, name_pos := {2, 9}, body := Body}] =
        maps:get(defs, Ast),
    [F1, F2, G, M, O, Ext, R1, R2, Inner, E, Extend, Opt] = Body,
    ?assertMatch(#{kind := field, label := required, type := {scalar, int32},
                   name := <<"a">>, number := 1, pos := {3, 3}}, F1),
    ?assertMatch(#{label := optional, type := {named, <<".pkg.Other">>},
                   options := [#{name := [{simple, <<"default">>}], value := {int, -5}},
                               #{name := [{simple, <<"deprecated">>}], value := {ident, <<"true">>}}]},
                 F2),
    ?assertMatch(#{kind := group, label := repeated, name := <<"Item">>, number := 3,
                   body := [#{kind := field, name := <<"name">>}]}, G),
    ?assertMatch(#{kind := field, label := none,
                   type := {map, {scalar, string}, {named, <<"Outer">>}}}, M),
    ?assertMatch(#{kind := oneof, name := <<"choice">>,
                   body := [#{kind := field, label := none}, #{kind := group, name := <<"G">>}]},
                 O),
    ?assertMatch(#{kind := extensions, ranges := [{100, 199}, {500, max}],
                   options := [#{value := {ident, <<"UNVERIFIED">>}}]}, Ext),
    ?assertMatch(#{kind := reserved, ranges := [{10, 10}, {20, 30}]}, R1),
    ?assertMatch(#{kind := reserved, names := [#{name := <<"foo">>}, #{name := <<"bar">>}]}, R2),
    ?assertMatch(#{kind := message, name := <<"Inner">>, body := []}, Inner),
    ?assertMatch(#{kind := enum, name := <<"E">>}, E),
    ?assertMatch(#{kind := extend, extendee := <<"Other">>,
                   body := [#{kind := field, name := <<"ext">>}]}, Extend),
    ?assertMatch(#{kind := option, name := [{ext, <<"my.opt">>}, {simple, <<"sub">>}],
                   value := {aggregate, [#{name := {field, <<"a">>}, value := {int, 1}}]}},
                 Opt).

proto3_message_test() ->
    Ast = ok(<<"syntax = \"proto3\";\n"
               "message A { int32 a = 1; optional string b = 2; repeated bytes c = 3; }">>),
    [#{body := [#{label := none}, #{label := optional}, #{label := repeated}]}] =
        maps:get(defs, Ast).

editions_message_test() ->
    Ast = ok(<<"edition = \"2023\";\n"
               "option features.field_presence = IMPLICIT;\n"
               "message A {\n"
               "  int32 a = 1 [features.field_presence = LEGACY_REQUIRED];\n"
               "  reserved foo, bar;\n"
               "  A child = 2 [features.message_encoding = DELIMITED];\n"
               "}">>),
    ?assertMatch([#{name := [{simple, <<"features">>}, {simple, <<"field_presence">>}],
                    value := {ident, <<"IMPLICIT">>}}], maps:get(options, Ast)),
    [#{body := [_, #{kind := reserved, names := [#{name := <<"foo">>}, #{name := <<"bar">>}]}, _]}] =
        maps:get(defs, Ast).

visibility_test() ->
    Ast = ok(<<"edition = \"2024\";\n"
               "export message A { local message B {} export enum E { E0 = 0; } }\n"
               "local enum F { F0 = 0; }\n"
               "message C {}">>),
    [#{visibility := export, body := [#{visibility := local}, #{visibility := export}]},
     #{kind := enum, visibility := local},
     #{visibility := default}] = maps:get(defs, Ast),
    one_error(<<"edition = \"2024\"; export service S {}">>, {1, 19},
              "visibility modifiers are valid only on 'message' and 'enum'"),
    %% 2023 里 export 不是关键字
    one_error(<<"edition = \"2023\"; export message A {}">>, {1, 19},
              "Expected top-level statement").

map_named_type_test() ->
    %% 名为 map 的消息类型：后面不是 "<" 就当普通类型
    Ast = ok(<<"syntax = \"proto3\"; message A { map m = 1; }">>),
    [#{body := [#{type := {named, <<"map">>}}]}] = maps:get(defs, Ast).

stream_named_type_test() ->
    Ast = ok(<<"syntax = \"proto3\"; service S { rpc M(stream) returns (stream stream); }">>),
    [#{body := [#{input := #{type := <<"stream">>, stream := false},
                  output := #{type := <<"stream">>, stream := true}}]}] = maps:get(defs, Ast).

%%====================================================================
%% 语法版本限制
%%====================================================================

label_rules_test() ->
    one_error(<<"syntax = \"proto2\"; message A { int32 a = 1; }">>, {1, 32},
              "Expected \"required\", \"optional\", or \"repeated\"."),
    %% proto3 的 required 语法上照收，由校验阶段报（protoc ValidateProto3Field，位置在类型上）
    ok(<<"syntax = \"proto3\"; message A { required int32 a = 1; }">>),
    one_error(<<"edition = \"2023\"; message A { optional int32 a = 1; }">>, {1, 31},
              "Label \"optional\" is not supported in editions"),
    one_error(<<"edition = \"2023\"; message A { required int32 a = 1; }">>, {1, 31},
              "Label \"required\" is not supported in editions"),
    one_error(<<"syntax = \"proto2\"; message A { oneof o { optional int32 a = 1; } }">>,
              {1, 42}, "Fields in oneofs must not have labels"),
    %% proto2 extend 里也要标签
    one_error(<<"syntax = \"proto2\"; extend A { int32 a = 1; }">>, {1, 31},
              "Expected \"required\", \"optional\", or \"repeated\".").

map_rules_test() ->
    one_error(<<"syntax = \"proto3\"; message A { repeated map<int32, int32> m = 1; }">>,
              {1, 32}, "not allowed on map fields"),
    one_error(<<"syntax = \"proto3\"; message A { oneof o { map<int32, int32> m = 1; } }">>,
              {1, 42}, "Map fields are not allowed in oneofs."),
    one_error(<<"syntax = \"proto2\"; extend A { map<int32, int32> m = 1; }">>,
              {1, 31}, "Map fields are not allowed to be extensions.").

group_rules_test() ->
    one_error(<<"syntax = \"proto3\"; message A { group G = 1 {} }">>, {1, 32},
              "Groups are not supported in proto3"),
    one_error(<<"edition = \"2023\"; message A { group G = 1 {} }">>, {1, 31},
              "Group syntax is no longer supported in editions"),
    one_error(<<"syntax = \"proto2\"; message A { optional group g = 1 {} }">>, {1, 47},
              "Group names must start with a capital letter."),
    one_error(<<"syntax = \"proto2\"; message A { optional group G = 1; }">>, {1, 52},
              "Missing group body.").

reserved_rules_test() ->
    one_error(<<"syntax = \"proto3\"; message A { reserved foo; }">>, {1, 32},
              "Reserved names must be string literals"),
    one_error(<<"edition = \"2023\"; message A { reserved \"foo\"; }">>, {1, 31},
              "Reserved names must be identifiers in editions"),
    %% enum 的保留范围允许负数，message 不允许
    Ast = ok(<<"syntax = \"proto3\"; enum E { E0 = 0; reserved -5 to -1, 10 to max; }">>),
    [#{body := [_, #{kind := reserved, ranges := [{-5, -1}, {10, max}]}]}] = maps:get(defs, Ast),
    one_error(<<"syntax = \"proto3\"; message A { reserved -1; }">>, {1, 41},
              "Expected field number range.").

%%====================================================================
%% enum / service / option
%%====================================================================

enum_test() ->
    Ast = ok(<<"syntax = \"proto2\";\n"
               "enum E { option allow_alias = true; A = 0; B = -1 [deprecated = true]; C = 0x10; }">>),
    [#{kind := enum, body := [#{kind := option}, #{kind := enum_value, name := <<"A">>, number := 0},
                              #{number := -1, options := [_]}, #{number := 16}]}] =
        maps:get(defs, Ast).

service_test() ->
    Ast = ok(<<"syntax = \"proto3\";\n"
               "service S {\n"
               "  option deprecated = true;\n"
               "  rpc A(.p.Req) returns (Resp);\n"
               "  rpc B(stream Req) returns (stream Resp) { option idempotency_level = NO_SIDE_EFFECTS; }\n"
               "  rpc C(Req) returns (Resp) {};\n"
               "}">>),
    [#{kind := service, body := [#{kind := option}, A, B, C]}] = maps:get(defs, Ast),
    ?assertMatch(#{name := <<"A">>, input := #{type := <<".p.Req">>, stream := false},
                   output := #{type := <<"Resp">>, stream := false}, options := []}, A),
    ?assertMatch(#{input := #{stream := true}, output := #{stream := true},
                   options := [#{name := [{simple, <<"idempotency_level">>}]}]}, B),
    ?assertMatch(#{name := <<"C">>, options := []}, C).

option_values_test() ->
    Ast = ok(<<"syntax = \"proto2\";\n"
               "option a = 1; option b = -2.5; option c = inf; option d = -inf;\n"
               "option e = \"x\" 'y'; option f = foo.bar; option (g) = +3; option (.h.i).j = -nan;\n"
               "option k = 1e400;">>),
    Vals = [V || #{value := V} <- maps:get(options, Ast)],
    ?assertEqual([{int, 1}, {float, -2.5}, {ident, <<"inf">>}, {neg_ident, <<"inf">>},
                  {string, <<"xy">>}, {ident, <<"foo.bar">>}, {int, 3}, {neg_ident, <<"nan">>},
                  {float, infinity}], Vals),
    [_, _, _, _, _, _, #{name := [{ext, <<"g">>}]}, #{name := [{ext, <<".h.i">>}, {simple, <<"j">>}]}, _] =
        maps:get(options, Ast).

aggregate_test() ->
    Ast = ok(<<"syntax = \"proto2\";\n"
               "option (x) = {\n"
               "  a: 1 b: -2.5, c: \"s\" 't'; d: ENUM\n"
               "  e { f: true } g < h: 1 > i: [1, 2, 3] j [ { k: 1 }, { k: 2 } ]\n"
               "  [pkg.ext]: 5 [type.googleapis.com/pkg.Msg] { z: 1 }\n"
               "  l: -inf m: []\n"
               "};">>),
    [#{value := {aggregate, Fields}}] = maps:get(options, Ast),
    ?assertEqual(
       [{{field, <<"a">>}, {int, 1}},
        {{field, <<"b">>}, {float, -2.5}},
        {{field, <<"c">>}, {string, <<"st">>}},
        {{field, <<"d">>}, {ident, <<"ENUM">>}},
        {{field, <<"e">>}, {message, [{{field, <<"f">>}, {ident, <<"true">>}}]}},
        {{field, <<"g">>}, {message, [{{field, <<"h">>}, {int, 1}}]}},
        {{field, <<"i">>}, {list, [{int, 1}, {int, 2}, {int, 3}]}},
        {{field, <<"j">>}, {list, [{message, [{{field, <<"k">>}, {int, 1}}]},
                                   {message, [{{field, <<"k">>}, {int, 2}}]}]}},
        {{ext, <<"pkg.ext">>}, {int, 5}},
        {{any, <<"type.googleapis.com">>, <<"pkg.Msg">>}, {message, [{{field, <<"z">>}, {int, 1}}]}},
        {{field, <<"l">>}, {neg_ident, <<"inf">>}},
        {{field, <<"m">>}, {list, []}}],
       strip_tf(Fields)).

strip_tf(Fields) ->
    [{N, strip_v(V)} || #{name := N, value := V} <- Fields].
strip_v({message, Fs}) -> {message, strip_tf(Fs)};
strip_v({list, Vs}) -> {list, [strip_v(V) || V <- Vs]};
strip_v(V) -> V.

%%====================================================================
%% 错误恢复
%%====================================================================

recovery_test() ->
    Src = <<"syntax = \"proto3\";\n"
            "message A {\n"
            "  int32 = 1;\n"             % 缺字段名
            "  string ok = 2;\n"
            "  message Broken { int32 x 3; }\n"   % 内层错误
            "  int32 also_ok = 4;\n"
            "}\n"
            "message B { int32 b = ; }\n"
            "message C { }\n">>,
    {error, Errs} = parse(Src),
    ?assertEqual([{{3, 9}, <<"Expected field name.">>},
                  {{5, 28}, <<"Missing field number.">>},
                  {{8, 23}, <<"Expected field number.">>}], Errs).

recovery_keeps_good_defs_test() ->
    %% 出错的语句被跳过，其余定义照常进 AST（这里借 parse_string 的内部行为：
    %% 有错就返回 error，所以只能通过错误数量间接验证没有连锁错误）
    {error, Errs} = parse(<<"syntax = \"proto3\"; message A { int32 a = 1 } message B {}">>),
    ?assertMatch([{{1, 44}, <<"Expected \";\".">>}], Errs).

unterminated_test() ->
    {error, Errs} = parse(<<"syntax = \"proto3\"; message A { int32 a = 1;">>),
    ?assertMatch([{_, <<"Reached end of input (missing \"}\").">>}], Errs).

top_level_garbage_test() ->
    one_error(<<"syntax = \"proto3\"; foo bar;">>, {1, 20}, "Expected top-level statement").

nesting_limit_test() ->
    Deep = iolist_to_binary(["syntax = \"proto3\";",
                             lists:duplicate(33, "message M {"), lists:duplicate(33, "}")]),
    {error, Errs} = parse(Deep),
    ?assertMatch([{_, <<"Reached maximum recursion limit for nested messages.">>} | _], Errs),
    Ok = iolist_to_binary(["syntax = \"proto3\";",
                           lists:duplicate(32, "message M {"), lists:duplicate(32, "}")]),
    ok(Ok).
