-module(bpc_json_SUITE).
-moduledoc """
JSON 映射（M5-01～03）里 conformance 不覆盖的部分：四个选项、oneof flat、扩展、
未知字段、错误、`bpb_wkt` 帮助函数、门面；外加按 runner 是否已构建决定跑不跑
conformance（`scripts/conformance.sh run`）。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [names_and_defaults, scalars, enums, maps_and_lists, oneof_flat, extensions, wkt, any,
     errors, ignore_unknown, wkt_helpers, facade, conformance].

init_per_suite(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "json"),
    Files = [{"j.proto", <<"syntax = \"proto3\"; package j;
import \"google/protobuf/any.proto\";
import \"google/protobuf/timestamp.proto\";
import \"google/protobuf/duration.proto\";
import \"google/protobuf/struct.proto\";
import \"google/protobuf/wrappers.proto\";
import \"google/protobuf/field_mask.proto\";
import \"google/protobuf/empty.proto\";
enum Color { COLOR_UNSPECIFIED = 0; RED = 1; GREEN = 2; }
message Sub { int32 x = 1; }
message M {
  int32 i32 = 1; int64 i64 = 2; uint64 u64 = 3; double d = 4; float f = 5; bool b = 6;
  string s = 7; bytes by = 8; Color c = 9; Sub sub = 10; optional int32 opt = 11;
  repeated int32 r = 12; map<string, Sub> ms = 13; map<int64, string> mi = 14; map<bool, Color> mb = 15;
  oneof choice { string name = 16; Sub child = 17; google.protobuf.Value v = 18; }
  string snake_case_name = 19; int32 custom = 20 [json_name = \"Custom-Name\"];
  google.protobuf.Timestamp ts = 21; google.protobuf.Duration du = 22; google.protobuf.Struct st = 23;
  google.protobuf.Int64Value w64 = 24; google.protobuf.FieldMask fm = 25; google.protobuf.Any any = 26;
  google.protobuf.Empty em = 27; google.protobuf.NullValue nv = 28; google.protobuf.ListValue lv = 29;
}
">>},
             {"jf.proto", <<"syntax = \"proto3\"; package jf; message M { oneof o { int32 a = 1; string b = 2; } }">>},
             {"jx.proto", <<"syntax = \"proto2\"; package jx; message Base { optional int32 a = 1; extensions 100 to 199; }
extend Base { optional string note = 100; repeated int32 nums = 101; }">>}],
    [ok = write(filename:join(Dir, N), S) || {N, S} <- Files],
    Mods = [begin
                Opts = case N of "jf.proto" -> [{oneof, flat}]; _ -> [] end,
                {ok, Outs} = beamai_protoc:compile_file(filename:join(Dir, N), [{out_erl, Dir} | Opts]),
                [begin
                     {ok, M, Bin} = compile:file(Erl, [binary, return_errors]),
                     {module, M} = code:load_binary(M, Erl, Bin),
                     ok = bpb_registry:register(M),
                     M
                 end || #{erl := Erl} <- Outs, Erl =/= none]
            end || {N, _} <- Files],
    [{mods, lists:append(Mods)} | Config].

end_per_suite(_Config) -> ok.

write(Path, Src) ->
    ok = filelib:ensure_dir(Path),
    file:write_file(Path, Src).

to(Msg) -> to(Msg, []).
to(Msg, Opts) -> j_pb:to_json(Msg, 'j.M', Opts).
from(T) -> from(T, []).
from(T, Opts) -> j_pb:from_json(T, 'j.M', Opts).
%% 文本往返（经 stdlib json）
text(Msg) -> iolist_to_binary(bpb_json:encode(to(Msg))).
untext(Bin) -> from(bpb_json:decode(Bin)).

json_error(F) ->
    try F() of V -> {no_error, V}
    catch error:{protobuf_json, R, _} -> R
    end.

%%--------------------------------------------------------------------

names_and_defaults(_Config) ->
    Zero = j_pb:decode_msg(<<>>, 'j.M'),
    %% 隐式存在性的零值、空 repeated / map 不输出
    ?assertEqual(#{}, to(Zero)),
    ?assertEqual(#{<<"snakeCaseName">> => <<"x">>, <<"Custom-Name">> => 3},
                 to(Zero#{snake_case_name => <<"x">>, custom => 3})),
    ?assertEqual(#{<<"snake_case_name">> => <<"x">>, <<"custom">> => 3},
                 to(Zero#{snake_case_name => <<"x">>, custom => 3}, [use_proto_names])),
    %% 输入原名、json 名都接受
    ?assertEqual(<<"y">>, maps:get(snake_case_name, from(#{<<"snake_case_name">> => <<"y">>}))),
    ?assertEqual(7, maps:get(custom, from(#{<<"Custom-Name">> => 7}))),
    ?assertEqual(duplicate_field,
                 json_error(fun() -> from(#{<<"snakeCaseName">> => <<"a">>, <<"snake_case_name">> => <<"b">>}) end)),
    %% emit_defaults
    D = to(Zero, [emit_defaults]),
    ?assertMatch(#{<<"i32">> := 0, <<"i64">> := <<"0">>, <<"d">> := +0.0, <<"b">> := false,
                   <<"s">> := <<>>, <<"c">> := <<"COLOR_UNSPECIFIED">>, <<"r">> := [], <<"ms">> := #{}}, D),
    %% 显式存在性：零值也输出
    ?assertEqual(#{<<"opt">> => 0}, to(Zero#{opt => 0})),
    ?assertEqual(Zero, from(#{})).

scalars(_Config) ->
    Msg = #{i32 => -5, i64 => -9007199254740993, u64 => 18446744073709551615, d => 1.5, f => 0.25,
            b => true, s => <<"中文"/utf8>>, by => <<0, 255, 1>>},
    J = to(Msg),
    ?assertMatch(#{<<"i32">> := -5, <<"i64">> := <<"-9007199254740993">>,
                   <<"u64">> := <<"18446744073709551615">>, <<"by">> := <<"AP8B">>}, J),
    ?assertEqual(maps:merge(from(#{}), Msg), untext(text(Msg))),
    %% 特殊浮点、引号里的数、指数写法、URL-safe base64
    ?assertMatch(#{d := nan, f := infinity}, from(#{<<"d">> => <<"NaN">>, <<"f">> => <<"Infinity">>})),
    ?assertEqual(#{<<"d">> => <<"-Infinity">>}, to(#{d => '-infinity'})),
    ?assertMatch(#{i32 := 100000, i64 := 12}, from(#{<<"i32">> => 1.0e5, <<"i64">> => <<"12">>})),
    ?assertMatch(#{i64 := 100}, from(#{<<"i64">> => <<"1e2">>})),
    ?assertMatch(#{by := <<251, 255>>}, from(#{<<"by">> => <<"-_8">>})),
    ?assertMatch(#{d := 2.5}, from(#{<<"d">> => <<"2.5">>})).

enums(_Config) ->
    ?assertEqual(#{<<"c">> => <<"GREEN">>}, to(#{c => 'GREEN'})),
    ?assertEqual(#{<<"c">> => 2}, to(#{c => 'GREEN'}, [enum_as_int])),
    %% open 枚举的未知值输出数字
    ?assertEqual(#{<<"c">> => 9}, to(#{c => 9})),
    ?assertMatch(#{c := 'RED'}, from(#{<<"c">> => 1})),
    ?assertMatch(#{c := 9}, from(#{<<"c">> => 9})),
    ?assertEqual(unknown_enum_value, json_error(fun() -> from(#{<<"c">> => <<"BLUE">>}) end)),
    %% NullValue：null 是值
    ?assertMatch(#{nv := 'NULL_VALUE'}, from(#{<<"nv">> => null})).

maps_and_lists(_Config) ->
    Msg = #{r => [1, 2], ms => #{<<"k">> => #{x => 1}}, mi => #{-3 => <<"a">>}, mb => #{true => 'RED'}},
    ?assertEqual(#{<<"r">> => [1, 2], <<"ms">> => #{<<"k">> => #{<<"x">> => 1}},
                   <<"mi">> => #{<<"-3">> => <<"a">>}, <<"mb">> => #{<<"true">> => <<"RED">>}}, to(Msg)),
    ?assertEqual(maps:merge(from(#{}), Msg), untext(text(Msg))),
    ?assertEqual(bad_map_key, json_error(fun() -> from(#{<<"mi">> => #{<<"x">> => <<"a">>}}) end)),
    ?assertEqual(null_in_list, json_error(fun() -> from(#{<<"r">> => [1, null]}) end)),
    %% null 的字段等于没设置
    ?assertEqual(from(#{}), from(#{<<"r">> => null, <<"sub">> => null})).

oneof_flat(_Config) ->
    ?assertEqual(#{<<"b">> => <<"x">>}, jf_pb:to_json(#{b => <<"x">>}, 'jf.M')),
    ?assertEqual(#{a => 3}, jf_pb:from_json(#{<<"a">> => 3}, 'jf.M')),
    ?assertEqual(oneof_conflict,
                 json_error(fun() -> jf_pb:from_json(#{<<"a">> => 3, <<"b">> => <<"x">>}, 'jf.M') end)),
    %% tagged
    ?assertEqual(#{<<"child">> => #{<<"x">> => 1}}, to(#{choice => {child, #{x => 1}}})),
    ?assertMatch(#{choice := {name, <<"n">>}}, from(#{<<"name">> => <<"n">>})),
    ?assertEqual(oneof_conflict, json_error(fun() -> from(#{<<"name">> => <<"n">>, <<"child">> => #{}}) end)),
    %% oneof 里的 Value 可以是 null
    ?assertMatch(#{choice := {v, #{kind := {null_value, 'NULL_VALUE'}}}}, from(#{<<"v">> => null})).

extensions(_Config) ->
    Msg = bpb_ext:set(bpb_ext:set(#{a => 1}, 'jx.note', <<"hi">>), 'jx.nums', [1, 2]),
    J = jx_pb:to_json(Msg, 'jx.Base'),
    ?assertEqual(#{<<"a">> => 1, <<"[jx.note]">> => <<"hi">>, <<"[jx.nums]">> => [1, 2]}, J),
    Back = jx_pb:from_json(J, 'jx.Base'),
    ?assertEqual(<<"hi">>, bpb_ext:get(Back, 'jx.note')),
    ?assertEqual([1, 2], bpb_ext:get(Back, 'jx.nums')),
    ?assertEqual(unknown_field, json_error(fun() -> jx_pb:from_json(#{<<"[jx.nope]">> => 1}, 'jx.Base') end)).

wkt(_Config) ->
    Msg = #{ts => #{seconds => 1, nanos => 500000000}, du => #{seconds => -1, nanos => -500000000},
            st => #{fields => #{<<"a">> => #{kind => {list_value, #{values => [#{kind => {number_value, 1.0}},
                                                                                #{kind => {null_value, 'NULL_VALUE'}}]}}}}},
            w64 => #{value => 5}, fm => #{paths => [<<"foo_bar">>, <<"x.y_z">>]}, em => #{},
            lv => #{values => [#{kind => {bool_value, true}}]}},
    J = to(Msg),
    ?assertMatch(#{<<"ts">> := <<"1970-01-01T00:00:01.500Z">>, <<"du">> := <<"-1.500s">>,
                   <<"st">> := #{<<"a">> := [1.0, null]}, <<"w64">> := <<"5">>,
                   <<"fm">> := <<"fooBar,x.yZ">>, <<"em">> := #{}, <<"lv">> := [true]}, J),
    ?assertEqual(maps:merge(from(#{}), Msg), untext(text(Msg))),
    ?assertMatch(#{ts := #{seconds := 0, nanos := 0}}, from(#{<<"ts">> => <<"1970-01-01T08:00:00+08:00">>})),
    ?assertEqual(bad_timestamp, json_error(fun() -> from(#{<<"ts">> => <<"1970-01-01T00:00:00z">>}) end)),
    ?assertEqual(bad_duration, json_error(fun() -> from(#{<<"du">> => <<"1">>}) end)),
    ?assertEqual(bad_field_mask, json_error(fun() -> from(#{<<"fm">> => <<"foo_bar">>}) end)),
    ?assertEqual(out_of_range, json_error(fun() -> to(#{ts => #{seconds => 253402300800}}) end)).

any(_Config) ->
    Sub = iolist_to_binary(j_pb:encode_msg(#{x => 7}, 'j.Sub')),
    Ts = iolist_to_binary(google_protobuf_timestamp_pb:encode_msg(#{seconds => 0}, 'google.protobuf.Timestamp')),
    A1 = #{type_url => <<"type.googleapis.com/j.Sub">>, value => Sub},
    A2 = #{type_url => <<"type.googleapis.com/google.protobuf.Timestamp">>, value => Ts},
    ?assertEqual(#{<<"any">> => #{<<"@type">> => <<"type.googleapis.com/j.Sub">>, <<"x">> => 7}}, to(#{any => A1})),
    ?assertEqual(#{<<"any">> => #{<<"@type">> => <<"type.googleapis.com/google.protobuf.Timestamp">>,
                                  <<"value">> => <<"1970-01-01T00:00:00Z">>}}, to(#{any => A2})),
    ?assertMatch(#{any := A1}, untext(text(#{any => A1}))),
    ?assertEqual(unknown_any_type,
                 json_error(fun() -> from(#{<<"any">> => #{<<"@type">> => <<"x/no.Such">>}}) end)).

errors(_Config) ->
    ?assertEqual(unknown_field, json_error(fun() -> from(#{<<"zz">> => 1}) end)),
    ?assertEqual(out_of_range, json_error(fun() -> from(#{<<"i32">> => 2147483648}) end)),
    ?assertEqual(bad_value, json_error(fun() -> from(#{<<"i32">> => 1.5}) end)),
    ?assertEqual(out_of_range, json_error(fun() -> from(#{<<"f">> => 1.0e39}) end)),
    ?assertEqual(bad_value, json_error(fun() -> from(#{<<"b">> => <<"true">>}) end)),
    ?assertEqual(expected_object, json_error(fun() -> from([1]) end)),
    ?assertEqual(duplicate_key, json_error(fun() -> bpb_json:decode(<<"{\"a\":1,\"a\":2}">>) end)),
    ?assertEqual(trailing_data, json_error(fun() -> bpb_json:decode(<<"{} x">>) end)),
    ?assertEqual(invalid_json, json_error(fun() -> bpb_json:decode(<<"{,}">>) end)),
    ?assertEqual(null, bpb_json:decode(<<" null ">>)).

ignore_unknown(_Config) ->
    ?assertEqual(from(#{}), from(#{<<"zz">> => 1, <<"c">> => <<"BLUE">>}, [ignore_unknown])),
    ?assertMatch(#{r := []}, from(#{<<"zz">> => [1]}, #{ignore_unknown => true})).

wkt_helpers(_Config) ->
    Ts = bpb_wkt:timestamp_from_system_time(-1500, millisecond),
    ?assertEqual(#{seconds => -2, nanos => 500000000}, Ts),
    ?assertEqual(-1500, bpb_wkt:timestamp_to_system_time(Ts, millisecond)),
    ?assertEqual(<<"1969-12-31T23:59:58.500Z">>, bpb_wkt:format_timestamp(-2, 500000000)),
    ?assertEqual({ok, -2, 500000000}, bpb_wkt:parse_timestamp(<<"1969-12-31T23:59:58.5Z">>)),
    ?assertEqual({{1970, 1, 1}, {0, 0, 1}}, bpb_wkt:timestamp_to_datetime(#{seconds => 1})),
    ?assertEqual(#{seconds => 86400, nanos => 0}, bpb_wkt:timestamp_from_datetime({{1970, 1, 2}, {0, 0, 0}})),
    ?assertEqual(error, bpb_wkt:parse_timestamp(<<"0000-01-01T00:00:00Z">>)),
    ?assertEqual(#{seconds => -1, nanos => -500000000}, bpb_wkt:duration_from(-1500, millisecond)),
    ?assertEqual(-1500, bpb_wkt:duration_to(#{seconds => -1, nanos => -500000000}, millisecond)),
    ?assertEqual(<<"0.000001s">>, bpb_wkt:format_duration(0, 1000)),
    ?assertEqual({ok, -3, -100000000}, bpb_wkt:parse_duration(<<"-3.1s">>)),
    Term = #{<<"a">> => [1.0, null, true, <<"s">>], <<"b">> => #{}},
    ?assertEqual(Term, bpb_wkt:struct_to_term(bpb_wkt:struct_from_term(Term))),
    ?assertEqual(<<"fooBar.bazQux">>, bpb_wkt:snake_to_camel(<<"foo_bar.baz_qux">>)),
    ?assertEqual({ok, <<"foo_bar.baz_qux">>}, bpb_wkt:camel_to_snake(<<"fooBar.bazQux">>)),
    ?assertEqual(error, bpb_wkt:camel_to_snake(<<"foo_bar">>)).

facade(_Config) ->
    {ok, J} = beamai_protobuf:to_json(#{i32 => 1, c => 'RED'}, 'j.M'),
    ?assertEqual(#{<<"i32">> => 1, <<"c">> => <<"RED">>}, json:decode(J)),
    ?assertMatch({ok, #{i32 := 1, c := 'RED'}}, beamai_protobuf:from_json(J, 'j.M')),
    ?assertMatch({error, {unknown_field, _}}, beamai_protobuf:from_json(<<"{\"q\":1}">>, 'j.M')),
    ?assertMatch({ok, #{i32 := 0}}, beamai_protobuf:from_json(<<"{\"q\":1}">>, 'j.M', [ignore_unknown])),
    ?assertEqual({error, {unknown_message, 'no.Such'}}, beamai_protobuf:to_json(#{}, 'no.Such')).

%% runner 没构建（scripts/conformance.sh build）时跳过；与 scripts/conformance.sh run 相同的参数
conformance(Config) ->
    Refs = os:getenv("BEAMAI_GRPC_REFS", filename:join(os:getenv("HOME"), ".cache/beamai_grpc-refs")),
    Runner = filename:join(Refs, "bin/conformance_test_runner-36.2"),
    Src = filename:join(Refs, "protobuf-v36.2"),
    case filelib:is_regular(Runner) andalso filelib:is_dir(Src) of
        false -> {skip, "conformance runner not built (scripts/conformance.sh build)"};
        true ->
            Out = filename:join(?config(priv_dir, Config), "conformance"),
            Testee = filename:join(Out, "beamai_conformance"),
            ok = beamai_conformance:build(Src, Testee),
            List = filename:join(root(), "test/conformance/failure_list.txt"),
            Port = open_port({spawn_executable, Runner},
                             [{args, ["--failure_list", List, "--output_dir", Out, "--maximum_edition", "2024",
                                      "--enforce_recommended", Testee]},
                              exit_status, stderr_to_stdout, binary]),
            {Status, Log} = collect(Port, []),
            Summary = [L || L <- binary:split(Log, <<"\n">>, [global]),
                            binary:match(L, [<<"CONFORMANCE SUITE">>, <<"ERROR, test=">>]) =/= nomatch],
            ct:pal("~ts", [lists:join("\n", Summary)]),
            ?assertEqual(0, Status)
    end.

collect(Port, Acc) ->
    receive
        {Port, {data, D}} -> collect(Port, [Acc, D]);
        {Port, {exit_status, S}} -> {S, iolist_to_binary(Acc)}
    after 900000 -> {timeout, iolist_to_binary(Acc)}
    end.

root() ->
    %% _build/test/lib/beamai_protoc/test → 仓库根
    Here = filename:dirname(code:which(?MODULE)),
    filename:dirname(filename:dirname(filename:dirname(filename:dirname(filename:dirname(Here))))).
