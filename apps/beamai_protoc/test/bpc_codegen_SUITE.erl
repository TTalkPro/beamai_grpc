-module(bpc_codegen_SUITE).
-moduledoc """
生成代码的语义（M4-03～M4-07），覆盖 gpb 对拍测不到的部分：closed 枚举未知值、
wire type 不符、未知字段保留 / 丢弃、深度上限、required、UTF-8、隐式存在性、
DELIMITED、确定性编码、oneof 平铺、合并、校验、扩展、descriptor、模块命名、
对外 API。每个用例把 .proto 写进 priv 目录，用 `beamai_protoc:compile_file/2`
生成后编译加载。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [closed_enum_unknown, open_enum_unknown, packed_and_expanded, wire_type_mismatch,
     unknown_fields, max_depth, required_fields, utf8, implicit_presence, negative_int32,
     last_wins_and_merge, delimited_editions, deterministic, oneof_flat, merge_msgs,
     verify_msg, extensions, descriptor, module_naming, errors, introspection, api,
     record_messages, record_wkt, record_enum_map_defaults, record_unknown_extensions,
     record_verify, record_flat_oneof, record_bootstrapped_dep, record_any_json,
     record_warnings, native_record_text, enum_only].

%%--------------------------------------------------------------------

%% 写出一组文件（第一个是要编译的），生成、编译、加载；返回模块名
gen(Config, Files) -> gen(Config, Files, []).

gen(Config, [{Main, _} | _] = Files, Opts) ->
    Dir = filename:join(?config(priv_dir, Config), "p" ++ integer_to_list(erlang:unique_integer([positive]))),
    [ok = write(filename:join(Dir, N), Src) || {N, Src} <- Files],
    {ok, Outs} = beamai_protoc:compile_files([filename:join(Dir, N) || {N, _} <- Files],
                                             [{include_paths, [Dir]}, {out_erl, Dir} | Opts]),
    [begin
         {ok, M, Bin} = compile:file(Erl, [binary, return_errors]),
         {module, M} = code:load_binary(M, Erl, Bin)
     end || #{erl := Erl} <- Outs, Erl =/= none],
    #{module := Mod} = hd([O || #{proto := P} = O <- Outs, filename:basename(P) =:= Main]),
    Mod.

write(Path, Src) ->
    ok = filelib:ensure_dir(Path),
    file:write_file(Path, Src).

%% 同 gen/3，但生成的模块全部按 warnings_as_errors 编译（告警即失败）；返回 {主模块, 目录}
gen_strict(Config, [{Main, _} | _] = Files, Opts) ->
    Dir = filename:join(?config(priv_dir, Config), "p" ++ integer_to_list(erlang:unique_integer([positive]))),
    [ok = write(filename:join(Dir, N), Src) || {N, Src} <- Files],
    {ok, Outs} = beamai_protoc:compile_files([filename:join(Dir, N) || {N, _} <- Files],
                                             [{include_paths, [Dir]}, {out_erl, Dir} | Opts]),
    [begin
         {ok, M, Bin, []} = compile:file(Erl, [binary, return, warnings_as_errors]),
         {module, M} = code:load_binary(M, Erl, Bin)
     end || #{erl := Erl} <- Outs, Erl =/= none],
    #{module := Mod} = hd([O || #{proto := P} = O <- Outs, filename:basename(P) =:= Main]),
    {Mod, Dir}.

%% 引用生成的 .hrl 写一个小模块（测试里用 #Rec{} 语法），编译加载
helper(Dir, Name, Hrl, Body) ->
    Path = filename:join(Dir, Name ++ ".erl"),
    ok = file:write_file(Path, ["-module(", Name, ").\n-compile([export_all, nowarn_export_all]).\n",
                                "-include(\"", Hrl, "\").\n", Body]),
    {ok, M, Bin, []} = compile:file(Path, [binary, return, warnings_as_errors, {i, Dir}]),
    {module, M} = code:load_binary(M, Path, Bin),
    M.

enc(Mod, Msg, Name) -> iolist_to_binary(Mod:encode_msg(Msg, Name)).

decode_error(Fun) ->
    try Fun() of V -> {no_error, V}
    catch error:{protobuf_decode, R, _} -> R
    end.

%%--------------------------------------------------------------------

closed_enum_unknown(Config) ->
    Mod = gen(Config, [{"ce.proto", <<"syntax = \"proto2\"; package ce;
enum E { Z = 0; A = 1; B = 2; }
message M { optional E e = 1; repeated E r = 2 [packed = true]; map<int32, E> m = 3; }
">>}]),
    %% 单个未知值：字段不出现，整个字段进 '$unknown'
    ?assertEqual(#{r => [], m => #{}, '$unknown' => <<8, 7>>}, Mod:decode_msg(<<8, 7>>, 'ce.M')),
    %% packed 里的未知值逐个单独放进 '$unknown'（expanded 形式）
    ?assertEqual(#{r => ['A', 'B'], m => #{}, '$unknown' => <<16, 7>>},
                 Mod:decode_msg(<<18, 3, 1, 7, 2>>, 'ce.M')),
    %% map 的值是未知枚举：整个条目进 '$unknown'
    Entry = <<26, 4, 8, 1, 16, 9>>,
    ?assertEqual(#{r => [], m => #{}, '$unknown' => Entry}, Mod:decode_msg(Entry, 'ce.M')),
    %% 原样编码回去
    ?assertEqual(<<8, 7>>, enc(Mod, Mod:decode_msg(<<8, 7>>, 'ce.M'), 'ce.M')).

open_enum_unknown(Config) ->
    Mod = gen(Config, [{"oe.proto", <<"syntax = \"proto3\"; package oe;
enum E { Z = 0; A = 1; }
message M { E e = 1; repeated E r = 2; }
">>}]),
    ?assertEqual(#{e => 7, r => ['A', 9]}, Mod:decode_msg(<<8, 7, 18, 2, 1, 9>>, 'oe.M')),
    ?assertEqual(<<8, 7, 18, 2, 1, 9>>, enc(Mod, #{e => 7, r => ['A', 9]}, 'oe.M')),
    %% 负数枚举值编成 10 字节
    ?assertEqual(11, byte_size(enc(Mod, #{e => -1}, 'oe.M'))).

packed_and_expanded(Config) ->
    Mod = gen(Config, [{"pe.proto", <<"syntax = \"proto3\"; package pe;
message M { repeated int32 p = 1; repeated int32 x = 2 [packed = false]; repeated sint64 s = 3; repeated double d = 4; }
">>}]),
    Packed = <<10, 3, 1, 2, 3>>,
    Expanded = <<8, 1, 8, 2, 8, 3>>,
    ?assertEqual([1, 2, 3], maps:get(p, Mod:decode_msg(Packed, 'pe.M'))),
    ?assertEqual([1, 2, 3], maps:get(p, Mod:decode_msg(Expanded, 'pe.M'))),
    ?assertEqual([1, 2, 3, 1, 2, 3], maps:get(p, Mod:decode_msg(<<Packed/binary, Expanded/binary>>, 'pe.M'))),
    %% proto3 缺省 packed；[packed = false] 的写 expanded
    ?assertEqual(Packed, enc(Mod, #{p => [1, 2, 3]}, 'pe.M')),
    ?assertEqual(<<16, 1, 16, 2>>, enc(Mod, #{x => [1, 2]}, 'pe.M')),
    ?assertEqual([1, 2], maps:get(x, Mod:decode_msg(<<18, 2, 1, 2>>, 'pe.M'))),
    ?assertEqual(#{p => [], x => [], s => [-1, 5], d => [1.5, infinity]},
                 Mod:decode_msg(enc(Mod, #{s => [-1, 5], d => [1.5, infinity]}, 'pe.M'), 'pe.M')).

wire_type_mismatch(Config) ->
    Mod = gen(Config, [{"wt.proto", <<"syntax = \"proto3\"; package wt; message M { int32 a = 1; string s = 2; }">>}]),
    %% 字段 1 收到长度前缀：当作未知字段
    ?assertEqual(#{a => 0, s => <<>>, '$unknown' => <<10, 1, 0>>}, Mod:decode_msg(<<10, 1, 0>>, 'wt.M')).

unknown_fields(Config) ->
    Mod = gen(Config, [{"uf.proto", <<"syntax = \"proto3\"; package uf; message M { int32 a = 1; }">>}]),
    Bin = <<8, 5, 160, 6, 9, 170, 6, 2, 104, 105, 189, 6, 1, 2, 3, 4>>,
    #{a := 5, '$unknown' := U} = Mod:decode_msg(Bin, 'uf.M'),
    ?assertEqual(binary:part(Bin, 2, byte_size(Bin) - 2), U),
    ?assertEqual(Bin, enc(Mod, Mod:decode_msg(Bin, 'uf.M'), 'uf.M')),
    ?assertEqual(#{a => 5}, Mod:decode_msg(Bin, 'uf.M', [discard_unknown])),
    %% 生成时关掉 preserve_unknown
    Mod2 = gen(Config, [{"uf2.proto", <<"syntax = \"proto3\"; package uf2; message M { int32 a = 1; }">>}],
               [{preserve_unknown, false}]),
    ?assertEqual(#{a => 5}, Mod2:decode_msg(Bin, 'uf2.M')).

max_depth(Config) ->
    Mod = gen(Config, [{"md.proto", <<"syntax = \"proto3\"; package md; message T { T t = 1; int32 v = 2; }">>}]),
    Deep = lists:foldl(fun(_, Acc) -> #{t => Acc} end, #{v => 1}, lists:seq(1, 5)),
    Bin = enc(Mod, Deep, 'md.T'),
    ?assertMatch(#{t := #{t := _}}, Mod:decode_msg(Bin, 'md.T')),
    ?assertEqual(max_depth, decode_error(fun() -> Mod:decode_msg(Bin, 'md.T', [{max_depth, 3}]) end)),
    ?assertMatch(#{}, Mod:decode_msg(Bin, 'md.T', [{max_depth, 5}])).

required_fields(Config) ->
    Mod = gen(Config, [{"rq.proto", <<"syntax = \"proto2\"; package rq; message M { required int32 a = 1; optional int32 b = 2; }">>}]),
    ?assertEqual(missing_required, decode_error(fun() -> Mod:decode_msg(<<16, 1>>, 'rq.M') end)),
    ?assertEqual(#{b => 1}, Mod:decode_msg(<<16, 1>>, 'rq.M', [{check_required, false}])),
    ?assertError({protobuf_encode, missing_required, _}, Mod:encode_msg(#{b => 1}, 'rq.M')),
    ?assertEqual(<<8, 3>>, enc(Mod, #{a => 3}, 'rq.M')).

utf8(Config) ->
    M3 = gen(Config, [{"u3.proto", <<"syntax = \"proto3\"; package u3; message M { string s = 1; bytes b = 2; }">>}]),
    M2 = gen(Config, [{"u2.proto", <<"syntax = \"proto2\"; package u2; message M { optional string s = 1; }">>}]),
    Bad = <<10, 2, 255, 254>>,
    ?assertEqual(invalid_utf8, decode_error(fun() -> M3:decode_msg(Bad, 'u3.M') end)),
    ?assertEqual(#{s => <<255, 254>>}, M2:decode_msg(Bad, 'u2.M')),
    ?assertEqual(#{s => <<>>, b => <<255>>}, M3:decode_msg(<<18, 1, 255>>, 'u3.M')),
    ?assertEqual(#{s => <<"中文"/utf8>>, b => <<>>},
                 M3:decode_msg(enc(M3, #{s => <<"中文"/utf8>>}, 'u3.M'), 'u3.M')).

implicit_presence(Config) ->
    Mod = gen(Config, [{"ip.proto", <<"syntax = \"proto3\"; package ip;
enum E { Z = 0; A = 1; }
message M { int32 i = 1; double d = 2; bool b = 3; string s = 4; E e = 5; optional int32 o = 6; float f = 7; }
">>}]),
    ?assertEqual(<<>>, enc(Mod, #{i => 0, d => 0.0, b => false, s => <<>>, e => 'Z', f => 0.0}, 'ip.M')),
    %% -0.0 要写；显式存在性的 optional 零值也写
    ?assertEqual(<<17, 0, 0, 0, 0, 0, 0, 0, 128>>, enc(Mod, #{d => -0.0}, 'ip.M')),
    ?assertEqual(<<48, 0>>, enc(Mod, #{o => 0}, 'ip.M')),
    ?assertEqual(#{i => 0, d => 0.0, b => false, s => <<>>, e => 'Z', f => 0.0},
                 Mod:decode_msg(<<>>, 'ip.M')),
    ?assertEqual(0, maps:get(o, Mod:decode_msg(<<48, 0>>, 'ip.M'))).

negative_int32(Config) ->
    Mod = gen(Config, [{"ni.proto", <<"syntax = \"proto3\"; package ni; message M { int32 a = 1; sint32 b = 2; uint32 c = 3; int64 d = 4; }">>}]),
    ?assertEqual(<<8, 255, 255, 255, 255, 255, 255, 255, 255, 255, 1>>, enc(Mod, #{a => -1}, 'ni.M')),
    ?assertEqual(<<16, 1>>, enc(Mod, #{b => -1}, 'ni.M')),
    ?assertEqual(-1, maps:get(a, Mod:decode_msg(<<8, 255, 255, 255, 255, 15>>, 'ni.M'))),
    %% int32 截断：64 位值只取低 32 位
    ?assertEqual(1, maps:get(a, Mod:decode_msg(<<8, 129, 128, 128, 128, 16>>, 'ni.M'))),
    ?assertEqual(-9223372036854775808,
                 maps:get(d, Mod:decode_msg(enc(Mod, #{d => -9223372036854775808}, 'ni.M'), 'ni.M'))).

last_wins_and_merge(Config) ->
    Mod = gen(Config, [{"lw.proto", <<"syntax = \"proto3\"; package lw;
message S { int32 x = 1; repeated int32 r = 2; }
message M { int32 a = 1; S s = 2; oneof o { S os = 3; int32 oi = 4; } }
">>}]),
    %% 标量取最后一个；singular message 合并
    Bin = <<8, 1, 8, 2, 18, 4, 8, 5, 16, 1, 18, 2, 16, 2>>,
    ?assertEqual(#{a => 2, s => #{x => 5, r => [1, 2]}}, Mod:decode_msg(Bin, 'lw.M')),
    %% oneof 里同一个消息成员也合并；换成员则替换
    ?assertEqual(#{a => 0, o => {os, #{x => 5, r => [1]}}},
                 Mod:decode_msg(<<26, 2, 8, 5, 26, 2, 16, 1>>, 'lw.M')),
    ?assertEqual(#{a => 0, o => {oi, 3}}, Mod:decode_msg(<<26, 2, 8, 5, 32, 3>>, 'lw.M')).

delimited_editions(Config) ->
    Mod = gen(Config, [{"de.proto", <<"edition = \"2023\"; package de;
message S { int32 x = 1; }
message M { S d = 1 [features.message_encoding = DELIMITED]; S l = 2; int32 i = 3 [features.field_presence = IMPLICIT]; }
">>}]),
    %% DELIMITED：START_GROUP(1) + 内容 + END_GROUP(1)
    ?assertEqual(<<11, 8, 7, 12, 18, 2, 8, 1>>, enc(Mod, #{d => #{x => 7}, l => #{x => 1}}, 'de.M')),
    ?assertEqual(#{d => #{x => 7}, l => #{x => 1}, i => 0},
                 Mod:decode_msg(<<11, 8, 7, 12, 18, 2, 8, 1>>, 'de.M')),
    %% editions 缺省显式存在性：零值也写；IMPLICIT 的不写
    ?assertEqual(<<>>, enc(Mod, #{i => 0}, 'de.M')).

deterministic(Config) ->
    Mod = gen(Config, [{"dt.proto", <<"syntax = \"proto3\"; package dt; message M { map<string, int32> m = 1; }">>}]),
    Map = maps:from_list([{integer_to_binary(I), I} || I <- lists:seq(1, 50)]),
    B = iolist_to_binary(Mod:encode_msg(#{m => Map}, 'dt.M', [deterministic])),
    Sorted = iolist_to_binary([[<<10>>, bpb_wire:encode_len([<<10>>, bpb_wire:encode_len(K), <<16>>, bpb_wire:encode_varint(V)])]
                               || {K, V} <- lists:sort(maps:to_list(Map))]),
    ?assertEqual(Sorted, B),
    ?assertEqual(#{m => Map}, Mod:decode_msg(B, 'dt.M')).

oneof_flat(Config) ->
    Mod = gen(Config, [{"of.proto", <<"syntax = \"proto3\"; package of; message S { int32 x = 1; }
message M { oneof o { int32 a = 1; S s = 2; } }">>}], [{oneof, flat}]),
    ?assertEqual(#{a => 3}, Mod:decode_msg(<<8, 3>>, 'of.M')),
    ?assertEqual(#{s => #{x => 0}}, Mod:decode_msg(<<8, 3, 18, 0>>, 'of.M')),
    ?assertEqual(<<8, 3>>, enc(Mod, #{a => 3}, 'of.M')).

merge_msgs(Config) ->
    Mod = gen(Config, [{"mg.proto", <<"syntax = \"proto3\"; package mg;
message S { int32 x = 1; int32 y = 2; }
message M { int32 a = 1; repeated int32 r = 2; S s = 3; map<string, int32> m = 4; oneof o { S os = 5; string ostr = 6; } }
">>}]),
    A = #{a => 1, r => [1], s => #{x => 1, y => 0}, m => #{<<"k">> => 1}, o => {os, #{x => 1, y => 0}}},
    B = #{a => 0, r => [2], s => #{x => 0, y => 2}, m => #{<<"k">> => 2, <<"j">> => 3}, o => {os, #{x => 0, y => 5}}},
    ?assertEqual(#{a => 1, r => [1, 2], s => #{x => 1, y => 2}, m => #{<<"k">> => 2, <<"j">> => 3},
                   o => {os, #{x => 1, y => 5}}},
                 Mod:merge_msgs(A, B, 'mg.M')),
    %% 与解码拼接后的结果一致
    ?assertEqual(Mod:merge_msgs(Mod:decode_msg(enc(Mod, A, 'mg.M'), 'mg.M'), Mod:decode_msg(enc(Mod, B, 'mg.M'), 'mg.M'), 'mg.M'),
                 Mod:decode_msg(<<(enc(Mod, A, 'mg.M'))/binary, (enc(Mod, B, 'mg.M'))/binary>>, 'mg.M')).

verify_msg(Config) ->
    Mod = gen(Config, [{"vf.proto", <<"syntax = \"proto2\"; package vf;
enum E { A = 1; }
message S { required int32 x = 1; }
message M { optional int32 a = 1; repeated string r = 2; optional S s = 3; optional E e = 4; map<int32, S> m = 5; }
">>}]),
    ?assertEqual(ok, Mod:verify_msg(#{a => 1, r => [<<"x">>], s => #{x => 1}, e => 'A'}, 'vf.M')),
    ?assertEqual({error, {[a], {bad_value, int32, 1 bsl 40}}}, Mod:verify_msg(#{a => 1 bsl 40}, 'vf.M')),
    ?assertEqual({error, {[r], {bad_value, string, 1}}}, Mod:verify_msg(#{r => [1]}, 'vf.M')),
    ?assertEqual({error, {[s], {missing_required, x}}}, Mod:verify_msg(#{s => #{}}, 'vf.M')),
    ?assertEqual({error, {[e], {bad_enum, 'B'}}}, Mod:verify_msg(#{e => 'B'}, 'vf.M')),
    ?assertEqual({error, {[zz], {bad_value, 1}}}, Mod:verify_msg(#{zz => 1}, 'vf.M')),
    ?assertEqual({error, {[m], {missing_required, x}}}, Mod:verify_msg(#{m => #{1 => #{}}}, 'vf.M')).

extensions(Config) ->
    Mod = gen(Config, [{"xu.proto", <<"syntax = \"proto2\"; package xu;
import \"xb.proto\";
message Sub { optional int32 v = 1; }
extend xb.Base { optional Sub sub = 100; repeated int32 nums = 101 [packed = true]; }
message Holder { extend xb.Base { optional string note = 102; } }
">>}, {"xb.proto", <<"syntax = \"proto2\"; package xb; message Base { optional int32 a = 1; extensions 100 to 199; }">>}]),
    ok = bpb_registry:register(Mod),
    ok = bpb_registry:register(xb_pb),
    Msg0 = bpb_ext:set(bpb_ext:set(#{a => 1}, 'xu.sub', #{v => 7}), 'xu.nums', [1, 2]),
    Msg1 = bpb_ext:set(Msg0, 'xu.Holder.note', <<"hi">>),
    Bin = iolist_to_binary(xb_pb:encode_msg(Msg1, 'xb.Base')),
    D = xb_pb:decode_msg(Bin, 'xb.Base'),
    ?assertMatch(#{a := 1, '$extensions' := #{100 := {raw, _}, 101 := {raw, _}, 102 := {raw, _}}}, D),
    ?assertEqual(#{v => 7}, bpb_ext:get(D, 'xu.sub')),
    ?assertEqual([1, 2], bpb_ext:get(D, 'xu.nums')),
    ?assertEqual(<<"hi">>, bpb_ext:get(D, 'xu.Holder.note')),
    ?assertEqual(undefined, bpb_ext:get(#{}, 'xu.sub')),
    %% 原始字节原样编码回去
    ?assertEqual(Bin, iolist_to_binary(xb_pb:encode_msg(D, 'xb.Base'))),
    ?assertEqual(3, length(Mod:extensions())).

descriptor(Config) ->
    Mod = gen(Config, [{"ds.proto", <<"syntax = \"proto2\"; package ds;
import \"google/protobuf/descriptor.proto\";
extend google.protobuf.FieldOptions {
  optional int32 keep = 50001 [retention = RETENTION_RUNTIME];
  optional int32 drop = 50002 [retention = RETENTION_SOURCE];
}
message M { optional int32 a = 1 [(keep) = 1, (drop) = 2]; }
">>}]),
    D = google_protobuf_descriptor_pb:decode_msg(Mod:descriptor(), 'google.protobuf.FileDescriptorProto'),
    ?assertMatch(#{name := <<"ds.proto">>, package := <<"ds">>}, D),
    #{message_type := [#{field := [#{options := Opts}]}]} = D,
    %% SOURCE 保留级的自定义选项被剥掉，RUNTIME 的保留（FieldOptions 有扩展范围，在 '$extensions' 里）
    ?assertEqual(#{50001 => {raw, <<136, 181, 24, 1>>}}, maps:get('$extensions', Opts)),
    ?assertEqual([google_protobuf_descriptor_pb], Mod:dependencies()).

module_naming(Config) ->
    Src = <<"syntax = \"proto3\"; package a.b; message M {}">>,
    ?assertEqual(mn_pb, gen(Config, [{"mn.proto", Src}])),
    ?assertEqual(x_mn2_y, gen(Config, [{"mn2.proto", Src}], [{module_name_prefix, "x_"}, {module_name_suffix, "_y"}])),
    ?assertEqual(a_b_pb, gen(Config, [{"mn3.proto", Src}], [{module_name, by_package}])),
    %% 引用 WKT：调用自举模块
    Mod = gen(Config, [{"wk.proto", <<"syntax = \"proto3\"; package wk; import \"google/protobuf/timestamp.proto\";
message M { google.protobuf.Timestamp t = 1; }">>}]),
    ?assertEqual([google_protobuf_timestamp_pb], Mod:dependencies()),
    ?assertEqual(#{t => #{seconds => 5, nanos => 0}},
                 Mod:decode_msg(enc(Mod, #{t => #{seconds => 5}}, 'wk.M'), 'wk.M')).

errors(Config) ->
    Mod = gen(Config, [{"er.proto", <<"syntax = \"proto2\"; package er;
message M { optional int32 a = 1; optional group G = 2 { optional int32 x = 3; } optional bytes b = 4; }">>}]),
    ?assertEqual(truncated, decode_error(fun() -> Mod:decode_msg(<<8>>, 'er.M') end)),
    ?assertEqual(truncated, decode_error(fun() -> Mod:decode_msg(<<34, 5, 1>>, 'er.M') end)),
    ?assertEqual(truncated, decode_error(fun() -> Mod:decode_msg(<<19, 24, 1>>, 'er.M') end)),
    ?assertEqual(unexpected_end_group, decode_error(fun() -> Mod:decode_msg(<<12>>, 'er.M') end)),
    ?assertEqual(invalid_wire_type, decode_error(fun() -> Mod:decode_msg(<<15>>, 'er.M') end)),
    ?assertEqual(invalid_field_number, decode_error(fun() -> Mod:decode_msg(<<0, 0>>, 'er.M') end)),
    ?assertEqual(unknown_message, decode_error(fun() -> Mod:decode_msg(<<>>, 'er.Nope') end)),
    ?assertError({protobuf_encode, not_a_map, _}, Mod:encode_msg(not_a_map, 'er.M')),
    ?assertEqual(#{g => #{x => 1}}, Mod:decode_msg(<<19, 24, 1, 20>>, 'er.M')).

introspection(Config) ->
    Mod = gen(Config, [{"is.proto", <<"syntax = \"proto3\"; package is;
enum E { Z = 0; A = 1; B = 1 [deprecated = true]; option allow_alias = true; }
message Req { map<string, int32> m = 1; }
message Resp {}
service Greeter { rpc SayHello(Req) returns (Resp); rpc Chat(stream Req) returns (stream Resp) { option idempotency_level = NO_SIDE_EFFECTS; } }
">>}]),
    ?assertEqual(<<"is.proto">>, Mod:file_name()),
    ?assertEqual(<<"is">>, Mod:package()),
    ?assertEqual(['is.Req', 'is.Resp'], Mod:message_names()),
    ?assertEqual(['is.E'], Mod:enum_names()),
    ?assertEqual('A', Mod:enum_symbol('is.E', 1)),
    ?assertEqual(1, Mod:enum_value('is.E', 'B')),
    ?assertEqual(9, Mod:enum_symbol('is.E', 9)),
    #{methods := [Say, Chat]} = Mod:service(<<"is.Greeter">>),
    ?assertMatch(#{erlang_name := say_hello, path := <<"/is.Greeter/SayHello">>, input := 'is.Req',
                   output := 'is.Resp', input_stream := false, output_stream := false}, Say),
    ?assertMatch(#{erlang_name := chat, input_stream := true, output_stream := true,
                   idempotency := 'NO_SIDE_EFFECTS'}, Chat),
    ?assertEqual([Mod:service(<<"is.Greeter">>)], Mod:services()),
    ok = bpb_registry:register(Mod),
    ?assertEqual({ok, Mod}, bpb_registry:lookup('is.Req')),
    ?assertEqual({ok, <<"is.proto">>}, bpb_descriptor:by_symbol(<<"is.Greeter.SayHello">>)),
    ?assertEqual({ok, #{m => #{<<"a">> => 1}}}, beamai_protobuf:decode(enc(Mod, #{m => #{<<"a">> => 1}}, 'is.Req'), 'is.Req')),
    ?assertMatch({error, {truncated, _}}, beamai_protobuf:decode(<<10>>, 'is.Req')).

api(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "api"),
    ok = write(filename:join(Dir, "proto/a.proto"), <<"syntax = \"proto3\"; package api; import \"b.proto\"; message A { B b = 1; }">>),
    ok = write(filename:join(Dir, "proto/b.proto"), <<"syntax = \"proto3\"; package api; message B {}">>),
    ok = write(filename:join(Dir, "proto/bad.proto"), <<"syntax = \"proto3\"; message X { int32 a = 1; int32 b = 1; }">>),
    Out = filename:join(Dir, "src"),
    Set = filename:join(Dir, "a.binpb"),
    {ok, [#{module := a_pb, erl := Erl, hrl := Hrl, deps := [<<"b.proto">>]}]} =
        beamai_protoc:compile_file(filename:join(Dir, "proto/a.proto"),
                                   [{out_erl, Out}, {out_hrl, filename:join(Dir, "include")},
                                    {descriptor_set_out, Set}]),
    ?assert(filelib:is_regular(Erl)),
    ?assertEqual(filename:join([Dir, "include", "a_pb.hrl"]), Hrl),
    {ok, SetBin} = file:read_file(Set),
    ?assertMatch(#{file := [#{name := <<"a.proto">>}]},
                 google_protobuf_descriptor_pb:decode_msg(SetBin, 'google.protobuf.FileDescriptorSet')),
    {error, [E], []} = beamai_protoc:compile_file(filename:join(Dir, "proto/bad.proto"), []),
    ?assertMatch("bad.proto:1:55: Field number 1 has already been used" ++ _,
                 unicode:characters_to_list(beamai_protoc:format_error(E))),
    {ok, Ir} = beamai_protoc:parse(filename:join(Dir, "proto/b.proto"), #{}),
    ?assertMatch(#{name := <<"b.proto">>, message_type := [#{name := <<"B">>}]}, Ir).

record_messages(Config) ->
    Mod = gen(Config,
              [{"rf.proto", <<"syntax = \"proto3\"; package rf;
message S { int32 x = 1; repeated int32 xs = 2; map<string,int32> m = 3; }
message M { optional int32 a = 1; S s = 2; repeated S rs = 3;
  oneof o { S os = 4; int32 oi = 5; } }
">>}],
              [{msg_format, records}]),
    Map = #{a => 1, s => #{x => 2, xs => [3], m => #{<<"k">> => 4}}, rs => [#{x => 5}],
            o => {os, #{x => 6}}},
    Rec = Mod:'$from_map'(Map, 'rf.M'),
    ?assertEqual({'rf.M', 1, {'rf.S', 2, [3], #{<<"k">> => 4}, <<>>},
                  [{'rf.S', 5, [], #{}, <<>>}], {os, {'rf.S', 6, [], #{}, <<>>}}, <<>>},
                 Rec),
    Dec = Mod:decode_msg(iolist_to_binary(Mod:encode_msg(Rec, 'rf.M')), 'rf.M'),
    Expected = Mod:'$to_map'(Rec, 'rf.M'),
    ?assertEqual(Rec, Dec),
    ?assertEqual(Expected, Mod:'$to_map'(Dec, 'rf.M')),
    Json = Mod:to_json(Rec, 'rf.M'),
    ?assertEqual(Expected, Mod:'$to_map'(Mod:from_json(Json, 'rf.M'), 'rf.M')),
    ?assertEqual(ok, Mod:verify_msg(Rec, 'rf.M')),
    Empty = Mod:'$from_map'(#{}, 'rf.M'),
    ?assertEqual(Expected, Mod:'$to_map'(Mod:merge_msgs(Rec, Empty, 'rf.M'), 'rf.M')).

record_wkt(Config) ->
    Mod = gen(Config,
              [{"rw.proto", <<"syntax = \"proto3\"; package rw;
import \"google/protobuf/timestamp.proto\";
message M { google.protobuf.Timestamp t = 1; }
">>}],
              [{msg_format, records}]),
    %% 自举 WKT 保持 map 表示，map 边界需要给出完整 map。
    Rec = Mod:'$from_map'(#{t => #{seconds => 5, nanos => 0}}, 'rw.M'),
    Dec = Mod:decode_msg(iolist_to_binary(Mod:encode_msg(Rec, 'rw.M')), 'rw.M'),
    ?assertEqual(Rec, Dec),
    ?assertEqual(#{t => #{seconds => 5, nanos => 0}}, Mod:'$to_map'(Dec, 'rw.M')).

%% proto3 枚举字段（本文件 / 导入）、map 字段（值是消息）的 record 缺省值：
%% #Rec{} 能直接编码，空消息解码出来就是 #Rec{}
record_enum_map_defaults(Config) ->
    {Mod, Dir} = gen_strict(Config,
        [{"rd.proto", <<"syntax = \"proto3\"; package rd;
import \"rde.proto\";
enum Color { RED = 0; GREEN = 1; }
message S { int32 x = 1; }
message M { Color color = 1; rde.Shade shade = 2; repeated Color colors = 3;
  map<string, S> by_name = 4; map<int32, int32> nums = 5; S s = 6; repeated S ss = 7;
  double d = 8; bool b = 9; bytes raw = 10; }
">>},
         {"rde.proto", <<"syntax = \"proto3\"; package rde; enum Shade { DARK = 0; LIGHT = 1; }">>}],
        [{msg_format, records}]),
    Helper = helper(Dir, "rd_helper", "rd_pb.hrl",
                    "default() -> #'rd.M'{}.\n"
                    "full() -> #'rd.M'{color = 'GREEN', shade = 'LIGHT', colors = ['GREEN', 'RED'],\n"
                    "                  by_name = #{<<\"k\">> => #'rd.S'{x = 3}}, nums = #{1 => 2},\n"
                    "                  s = #'rd.S'{x = 4}, ss = [#'rd.S'{x = 5}]}.\n"),
    Default = Helper:default(),
    ?assertMatch({'rd.M', 'RED', 'DARK', [], #{}, #{}, undefined, [], +0.0, false, <<>>, <<>>},
                 Default),
    ?assertEqual(<<>>, enc(Mod, Default, 'rd.M')),
    ?assertEqual(Default, Mod:decode_msg(<<>>, 'rd.M')),
    ?assertEqual(Default, Mod:'$from_map'(#{}, 'rd.M')),
    Full = Helper:full(),
    ?assertEqual(Full, Mod:decode_msg(enc(Mod, Full, 'rd.M'), 'rd.M')),
    ?assertEqual(Full, Mod:from_json(Mod:to_json(Full, 'rd.M'), 'rd.M')).

%% 未知字段与扩展经 record 往返不丢；merge_msgs 也保留
record_unknown_extensions(Config) ->
    {Mod, _Dir} = gen_strict(Config,
        [{"ru.proto", <<"syntax = \"proto2\"; package ru;
message M { optional int32 a = 1; extensions 100 to 199; }
extend M { optional int32 ext = 100; }
">>}],
        [{msg_format, records}]),
    Ext = <<160, 6, 5>>,           %% 100: varint 5
    Unk = <<152, 15, 7>>,          %% 243: varint 7
    Bin = <<8, 1, Ext/binary, Unk/binary>>,
    Rec = Mod:decode_msg(Bin, 'ru.M'),
    ?assertMatch({'ru.M', 1, Unk, #{100 := {raw, Ext}}}, Rec),
    ?assertEqual(Bin, enc(Mod, Rec, 'ru.M')),
    ?assertEqual(#{a => 1, '$unknown' => Unk, '$extensions' => #{100 => {raw, Ext}}},
                 Mod:'$to_map'(Rec, 'ru.M')),
    Merged = Mod:merge_msgs(Rec, Mod:decode_msg(<<8, 2>>, 'ru.M'), 'ru.M'),
    ?assertMatch({'ru.M', 2, Unk, #{100 := {raw, Ext}}}, Merged),
    %% 空的未知字段 / 扩展不进 map
    ?assertEqual(#{a => 1}, Mod:'$to_map'(Mod:decode_msg(<<8, 1>>, 'ru.M'), 'ru.M')).

%% verify_msg 在 records 格式下照样返回 {error, {Path, Reason}}，不抛异常
record_verify(Config) ->
    {Mod, _Dir} = gen_strict(Config,
        [{"rv.proto", <<"syntax = \"proto3\"; package rv;
message S { int32 x = 1; }
message M { S s = 1; repeated S ss = 2; map<string, S> m = 3; int32 i = 4; }
">>}],
        [{msg_format, records}]),
    Ok = Mod:'$from_map'(#{s => #{x => 1}, ss => [#{x => 2}], m => #{<<"k">> => #{x => 3}}}, 'rv.M'),
    ?assertEqual(ok, Mod:verify_msg(Ok, 'rv.M')),
    Bad = fun(Pos, V) -> setelement(Pos, Ok, V) end,
    ?assertMatch({error, {[s], _}}, Mod:verify_msg(Bad(2, 5), 'rv.M')),
    ?assertMatch({error, {[ss], _}}, Mod:verify_msg(Bad(3, foo), 'rv.M')),
    ?assertMatch({error, {[ss | _], _}}, Mod:verify_msg(Bad(3, [7]), 'rv.M')),
    ?assertMatch({error, {[m], _}}, Mod:verify_msg(Bad(4, [x]), 'rv.M')),
    ?assertMatch({error, {[i], _}}, Mod:verify_msg(Bad(5, <<"x">>), 'rv.M')),
    BadS = setelement(2, Mod:'$from_map'(#{}, 'rv.S'), a),
    ?assertMatch({error, {[s, x], _}}, Mod:verify_msg(Bad(2, BadS), 'rv.M')),
    ?assertMatch({error, {[], _}}, Mod:verify_msg(Mod:'$from_map'(#{}, 'rv.S'), 'rv.M')),
    ?assertMatch({error, {[], _}}, Mod:verify_msg(42, 'rv.M')),
    ?assertError({protobuf_encode, _, _}, Mod:encode_msg(Bad(2, 5), 'rv.M')).

%% records + oneof flat：每个成员是 record 的一个字段
record_flat_oneof(Config) ->
    {Mod, _Dir} = gen_strict(Config,
        [{"rof.proto", <<"syntax = \"proto3\"; package rof; message S { int32 x = 1; }
message M { oneof o { int32 a = 1; S s = 2; } }">>}],
        [{msg_format, records}, {oneof, flat}]),
    Rec = Mod:decode_msg(<<8, 3, 18, 2, 8, 4>>, 'rof.M'),
    ?assertEqual({'rof.M', undefined, {'rof.S', 4, <<>>}, <<>>}, Rec),
    ?assertEqual(<<18, 2, 8, 4>>, enc(Mod, Rec, 'rof.M')).

%% 字段类型来自自举模块（包括 google/protobuf/compiler/plugin.proto）：那边是 map，直接透传
record_bootstrapped_dep(Config) ->
    {Mod, _Dir} = gen_strict(Config,
        [{"rp.proto", <<"syntax = \"proto3\"; package rp;
import \"google/protobuf/compiler/plugin.proto\";
import \"google/protobuf/duration.proto\";
message W { google.protobuf.compiler.CodeGeneratorRequest req = 1;
  repeated google.protobuf.Duration ds = 2; }
">>}],
        [{msg_format, records}]),
    ?assert(lists:member(google_protobuf_plugin_pb, bpc_gen_erl:bootstrapped_modules())),
    Rec = Mod:'$from_map'(#{req => #{parameter => <<"x">>}, ds => [#{seconds => 1, nanos => 0}]},
                          'rp.W'),
    Dec = Mod:decode_msg(enc(Mod, Rec, 'rp.W'), 'rp.W'),
    ?assertMatch({'rp.W', #{parameter := <<"x">>}, [#{seconds := 1}], <<>>}, Dec).

%% Any 里装 records 格式的消息：JSON 运行时内部按 map 处理
record_any_json(Config) ->
    {Mod, _Dir} = gen_strict(Config,
        [{"ra.proto", <<"syntax = \"proto3\"; package ra;
import \"google/protobuf/any.proto\";
message Inner { double d = 1; }
message M { repeated google.protobuf.Any anys = 1; }
">>}],
        [{msg_format, records}]),
    ok = bpb_registry:register(Mod),
    Inner = enc(Mod, Mod:'$from_map'(#{d => 2.0}, 'ra.Inner'), 'ra.Inner'),
    Url = <<"type.googleapis.com/ra.Inner">>,
    Rec = Mod:'$from_map'(#{anys => [#{type_url => Url, value => Inner}]}, 'ra.M'),
    Json = Mod:to_json(Rec, 'ra.M'),
    ?assertEqual(#{<<"anys">> => [#{<<"@type">> => Url, <<"d">> => 2.0}]}, Json),
    ?assertEqual(Rec, Mod:from_json(Json, 'ra.M')).

%% records 输出（含只有枚举的文件）在 warnings_as_errors 下编译通过
record_warnings(Config) ->
    {_Mod, _Dir} = gen_strict(Config,
        [{"rwa.proto", <<"syntax = \"proto2\"; package rwa;
import \"rwe.proto\";
message M { optional M parent = 1; optional group G = 2 { optional int32 y = 3; }
  map<string, M> m = 4; repeated M rs = 5; optional rwe.E e = 6; }
">>},
         {"rwe.proto", <<"syntax = \"proto3\"; package rwe; enum E { E0 = 0; }">>}],
        [{msg_format, records}]),
    ok.

%% native_records：OTP 28 编译不了，只检查文本——-record #Name{} 在 -module 之后，
%% 能扫描，改写成 tuple record 的写法后能解析（字段部分语法正确）
native_record_text(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "native"),
    ok = write(filename:join(Dir, "nf.proto"),
               <<"syntax = \"proto3\"; package nf; message M { int32 a = 1; bytes b = 2;
  double d = 3; repeated int32 r = 4; map<string, int32> m = 5; }">>),
    {ok, [#{erl := Erl, hrl := Hrl}]} =
        beamai_protoc:compile_file(filename:join(Dir, "nf.proto"),
                                   [{msg_format, native_records}, {out_erl, Dir},
                                    {out_hrl, Dir}, {include_paths, [Dir]}]),
    {ok, ErlSrc} = file:read_file(Erl),
    {ok, HrlSrc} = file:read_file(Hrl),
    {ModPos, _} = binary:match(ErlSrc, <<"-module(nf_pb).">>),
    {RecPos, _} = binary:match(ErlSrc, <<"-record #">>),
    ?assert(ModPos < RecPos),
    ?assertNotEqual(nomatch, binary:match(ErlSrc, <<"-export_record">>)),
    ?assertNotEqual(nomatch, binary:match(HrlSrc, <<"-import_record">>)),
    [RecLine] = [L || L <- binary:split(ErlSrc, <<"\n">>, [global]),
                      binary:match(L, <<"-record #">>) =/= nomatch],
    {ok, Toks, _} = erl_scan:string(binary_to_list(RecLine)),
    ?assertNot(lists:keymember('=<', 1, Toks)),
    %% -record #Name{Fields}.  →  -record(Name, {Fields}).
    [{'-', _}, {atom, _, record}, {'#', _}, Name | Body] = Toks,
    {[{dot, _} = Dot, {'}', _} = Close | RevFields], _} = {lists:reverse(Body), ok},
    Tuple = [{'-', 1}, {atom, 1, record}, {'(', 1}, Name, {',', 1}]
        ++ lists:reverse(RevFields) ++ [Close, {')', 1}, Dot],
    ?assertMatch({ok, {attribute, _, record, {'nf.M', [_, _, _, _, _, _]}}},
                 erl_parse:parse_form(Tuple)),
    %% record 的匹配不用 element/2（native record 不是 tuple）
    ?assertEqual(nomatch, binary:match(ErlSrc, <<"element(1">>)).

%% 只有枚举的文件（如 google/rpc/code.proto）：消息函数照常报 unknown_message，枚举可用；
%% 消息相关函数和枚举编码函数带 nowarn_function（否则 dialyzer 报 no_return / 不可能的 guard）
enum_only(Config) ->
    Mod = gen(Config, [{"eo.proto", <<"syntax = \"proto3\"; package eo; enum Code { OK = 0; BAD = 1; }">>}]),
    ?assertEqual([], Mod:message_names()),
    ?assertEqual(1, Mod:enum_value('eo.Code', 'BAD')),
    ?assertError({protobuf_encode, unknown_message, _}, Mod:encode_msg(#{}, 'eo.X')),
    ?assertError({protobuf_decode, unknown_message, _}, Mod:decode_msg(<<>>, 'eo.X')),
    %% -dialyzer 属性不进 module_info，读生成的源文件（gen/3 用 .erl 路径加载，code:which 就是它）
    {ok, Src} = file:read_file(code:which(Mod)),
    ?assertNotEqual(nomatch, binary:match(Src, <<"-dialyzer({nowarn_function,">>)),
    %% erl_prettypr 把 F/A 列表排成 {F, A}
    ?assertMatch({match, _}, re:run(Src, "\\{ee_1, 1\\}")),
    ?assertMatch({match, _}, re:run(Src, "\\{'\\$decode', 5\\}")),
    %% 有消息的文件不带
    Mod2 = gen(Config, [{"em.proto", <<"syntax = \"proto3\"; package em; message M {}">>}]),
    {ok, Src2} = file:read_file(code:which(Mod2)),
    ?assertEqual(nomatch, binary:match(Src2, <<"-dialyzer">>)).
