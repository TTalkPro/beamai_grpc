-module(bpc_middle_tests).
-moduledoc "中端单元测试：不依赖 protoc，源码写在测试里；期望的诊断都是 protoc 36.2 的实际输出。".
-include_lib("eunit/include/eunit.hrl").

%% 把 [{Name, Source}] 写进临时目录，编译第一个文件
compile(Files) -> compile(Files, #{}).

compile([{Main, _} | _] = Files, Opts) ->
    Dir = filename:join(case os:getenv("TMPDIR") of false -> "/tmp"; T -> T end,
                        "bpc_middle_tests_" ++ os:getpid() ++ "_"
                        ++ integer_to_list(erlang:unique_integer([positive]))),
    try
        [begin
             P = filename:join(Dir, N),
             ok = filelib:ensure_dir(P),
             ok = file:write_file(P, Src)
         end || {N, Src} <- Files],
        bpc_front:compile([unicode:characters_to_binary(Main)],
                          maps:merge(#{include_paths => [Dir]}, Opts))
    after
        file:del_dir_r(Dir)
    end.

ir(Src) ->
    {ok, #{irs := Irs}, _} = compile([{"t.proto", Src}]),
    maps:get(<<"t.proto">>, Irs).

errors(Files) ->
    {error, Diags} = compile(Files),
    [unicode:characters_to_list(bpc_diag:format(D)) || D <- bpc_diag:errors(Diags)].

first_error(Src) ->
    hd(errors([{"t.proto", Src}])).

%%====================================================================
%% 命名与格式
%%====================================================================

naming_test() ->
    ?assertEqual(<<"MyMapEntry">>, bpc_symbols:map_entry_name(<<"my_map">>)),
    ?assertEqual(<<"FooEntry">>, bpc_symbols:map_entry_name(<<"_foo">>)),
    ?assertEqual(<<"LeadingUnder">>, bpc_symbols:json_name(<<"_leading__under">>)),
    ?assertEqual(<<"fooBar1">>, bpc_symbols:json_name(<<"foo_bar1">>)).

format_default_test() ->
    ?assertEqual(<<"inf">>, bpc_ir:format_double(infinity)),
    ?assertEqual(<<"-1.5e-07">>, bpc_ir:format_double(-1.5e-7)),
    ?assertEqual(<<"0.33333333333333331">>, bpc_ir:format_double(1 / 3)),
    ?assertEqual(<<"1e+10">>, bpc_ir:format_float(1.0e10)),
    ?assertEqual(<<"0.1">>, bpc_ir:format_float(element(1, decode_f32(0.1)))),
    ?assertEqual(<<"\\377\\001z\\n\\\"">>, bpc_ir:c_escape(<<255, 1, $z, $\n, $">>)).

decode_f32(X) -> <<F:32/float>> = <<X:32/float>>, {F}.

default_values_test() ->
    #{message_type := [#{field := Fs}]} =
        ir(<<"syntax = \"proto2\";\n"
             "enum E { A = 1; B = 2; }\n"
             "message M {\n"
             "  optional int32 a = 1 [default = 0x10];\n"
             "  optional E e = 2 [default = B];\n"
             "  optional bytes b = 3 [default = \"\\377z\"];\n"
             "  optional double d = 4 [default = -inf];\n"
             "}\n">>),
    ?assertEqual([<<"16">>, <<"B">>, <<"\\377z">>, <<"-inf">>],
                 [maps:get(default_value, F) || F <- Fs]).

%%====================================================================
%% 名字解析
%%====================================================================

innermost_scope_test() ->
    E = first_error(<<"syntax = \"proto2\";\n"
                      "message Bar { message Baz {} }\n"
                      "message Foo {\n"
                      "  message Bar {}\n"
                      "  optional Bar.Baz baz = 1;\n"
                      "}\n">>),
    ?assertEqual("t.proto:5:12: \"Bar.Baz\" is resolved to \"Foo.Bar.Baz\", which is not "
                 "defined. The innermost scope is searched first in name resolution. Consider "
                 "using a leading '.'(i.e., \".Bar.Baz\") to start from the outermost scope.", E).

not_imported_test() ->
    [E | _] = errors([{"a.proto", "syntax = \"proto3\"; import \"b.proto\"; message A { C c = 1; }"},
                      {"b.proto", "syntax = \"proto3\"; import \"c.proto\";"},
                      {"c.proto", "syntax = \"proto3\"; message C {}"}]),
    ?assertEqual("a.proto:1:50: \"C\" seems to be defined in \"c.proto\", which is not imported "
                 "by \"a.proto\".  To use it here, please add the necessary import.", E).

public_import_test() ->
    {ok, _, _} = compile([{"a.proto", "syntax = \"proto3\"; import \"b.proto\"; message A { C c = 1; }"},
                          {"b.proto", "syntax = \"proto3\"; import public \"c.proto\";"},
                          {"c.proto", "syntax = \"proto3\"; message C {}"}]).

duplicate_symbol_test() ->
    ?assertEqual("t.proto:1:63: \"x\" is already defined in \"p.A\".",
                 first_error(<<"syntax = \"proto3\"; package p; message A { int32 x = 1; string x = 2; }">>)).

dependency_failed_test() ->
    Es = errors([{"a.proto", "syntax = \"proto3\";\nimport \"b.proto\";\nmessage A {}"},
                 {"b.proto", "syntax = \"proto3\"; message B { Nope n = 1; }"}]),
    ?assert(lists:member("a.proto:2:1: Import \"b.proto\" was not found or had errors.", Es)).

unused_import_test() ->
    {ok, _, [W]} = compile([{"a.proto", "syntax = \"proto3\";\nimport \"b.proto\";\nmessage A {}"},
                            {"b.proto", "syntax = \"proto3\"; message B {}"}]),
    ?assertEqual("a.proto:2:1: warning: Import b.proto is unused.",
                 unicode:characters_to_list(bpc_diag:format(W))),
    %% 用在选项里也算用到
    {ok, _, []} = compile([{"a.proto", "syntax = \"proto3\";\nimport \"b.proto\";\n"
                                       "message A { int32 x = 1 [(o) = 3]; }"},
                           {"b.proto", "syntax = \"proto3\"; import \"google/protobuf/descriptor.proto\";\n"
                                       "extend google.protobuf.FieldOptions { int32 o = 50000; }"}]).

%%====================================================================
%% 选项
%%====================================================================

custom_option_test() ->
    Ir = ir(<<"syntax = \"proto2\"; import \"google/protobuf/descriptor.proto\";\n"
              "extend google.protobuf.MessageOptions { optional int32 n = 50001;\n"
              "  optional Sub s = 50002; }\n"
              "message Sub { optional int32 a = 1; repeated string b = 2; }\n"
              "message M { option (n) = 7; option (s) = { a: 1 b: [\"q\", \"r\"] }; }\n">>),
    #{message_type := [_Sub, #{options := Opts}]} = Ir,
    ?assertEqual([{varint, 50001, 7}, {length_delimited, 50002, <<8, 1, 18, 1, $q, 18, 1, $r>>}],
                 maps:get('$unknowns', Opts)).

option_errors_test() ->
    Pre = "syntax = \"proto2\"; import \"google/protobuf/descriptor.proto\";\n"
          "extend google.protobuf.FileOptions { optional int32 n = 50001; optional E e = 50002; }\n"
          "enum E { A = 1; } enum F { B = 1; }\n",
    ?assertEqual("t.proto:4:8: Option \"(nope)\" unknown. Ensure that your proto definition file "
                 "imports the proto which defines the option (i.e. via import option after "
                 "edition 2024).",
                 first_error(Pre ++ "option (nope) = 1;\n")),
    ?assertEqual("t.proto:5:8: Option \"(n)\" was already set.",
                 first_error(Pre ++ "option (n) = 1;\noption (n) = 2;\n")),
    ?assertEqual("t.proto:4:14: Value out of range, -2147483648 to 2147483647, for int32 option \"n\".",
                 first_error(Pre ++ "option (n) = 3000000000;\n")),
    ?assertEqual("t.proto:4:14: Enum type \"E\" has no value named \"B\" for option \"e\". "
                 "This appears to be a value from a sibling type.",
                 first_error(Pre ++ "option (e) = B;\n")).

%%====================================================================
%% 特性
%%====================================================================

features_resolution_test() ->
    {ok, #{resolved := R}, _} =
        compile([{"t.proto", "edition = \"2023\"; package p;\n"
                             "option features.field_presence = IMPLICIT;\n"
                             "message M {\n"
                             "  int32 a = 1;\n"
                             "  int32 b = 2 [features.field_presence = EXPLICIT];\n"
                             "  repeated int32 c = 3;\n"
                             "  repeated int32 d = 4 [features.repeated_field_encoding = EXPANDED];\n"
                             "  string s = 5;\n"
                             "}\n"}]),
    Res = maps:get(<<"t.proto">>, R),
    F = fun(N) -> maps:get(<<"p.M.", N/binary>>, Res) end,
    ?assertMatch(#{features := #{field_presence := 'IMPLICIT'}, has_presence := false}, F(<<"a">>)),
    ?assertMatch(#{features := #{field_presence := 'EXPLICIT'}, has_presence := true}, F(<<"b">>)),
    ?assertMatch(#{is_packed := true}, F(<<"c">>)),
    ?assertMatch(#{is_packed := false}, F(<<"d">>)),
    ?assertMatch(#{requires_utf8_validation := true}, F(<<"s">>)).

legacy_features_test() ->
    {ok, #{resolved := R}, _} =
        compile([{"t.proto", "syntax = \"proto2\"; package p;\n"
                             "message M { required int32 a = 1; repeated int32 b = 2 [packed = true];\n"
                             "  optional group G = 3 { optional int32 x = 1; } }\n"}]),
    Res = maps:get(<<"t.proto">>, R),
    ?assertMatch(#{features := #{field_presence := 'LEGACY_REQUIRED'}, is_required := true},
                 maps:get(<<"p.M.a">>, Res)),
    ?assertMatch(#{is_packed := true}, maps:get(<<"p.M.b">>, Res)),
    ?assertMatch(#{features := #{message_encoding := 'DELIMITED'}, is_delimited := true},
                 maps:get(<<"p.M.g">>, Res)),
    ?assertEqual("t.proto:1:49: Features are only valid under editions.",
                 first_error(<<"syntax = \"proto3\"; package p; message M { int32 a = 1 "
                               "[features.field_presence = EXPLICIT]; }">>)).
