-module(bpc_middle_SUITE).
-moduledoc """
中端对拍（M3-08 / M3-09）：拿 protoc 当参照。

1. `ir_vs_protoc`：语料里 protoc 能编译的每个文件，`bpc_front` 产出的 IR 与
   `protoc --descriptor_set_out --retain_options` 的 FileDescriptorProto（自举的
   descriptor 模块解码）完全相等，含选项（自定义选项按字节比较）。
3. `descriptor_bytes_vs_protoc`：同一批文件，IR 经 `bpc_gen_descriptor:encode/1` 编码后与
   protoc 输出的字节完全相同（检验生成的编码器：字段顺序、packed、未知字段位置）。
2. `edition_defaults_vs_protoc`：每个 edition 的特性缺省值（含 `pb.cpp`）与
   `protoc --edition_defaults_out` 相同。

参考资料或 protoc 不存在时跳过（`scripts/fetch-refs.sh --with-protoc`）。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([ir_vs_protoc/1, edition_defaults_vs_protoc/1, descriptor_bytes_vs_protoc/1]).

all() -> [ir_vs_protoc, edition_defaults_vs_protoc, descriptor_bytes_vs_protoc].

init_per_suite(Config) ->
    case bpc_protoc_ref:protoc() of
        false -> {skip, "protoc not found; run scripts/fetch-refs.sh --with-protoc"};
        _ ->
            bpc_protoc_ref:ensure_decoder(),
            Config
    end.

end_per_suite(_Config) ->
    ok.

corpus() ->
    Refs = bpc_protoc_ref:refs_dir(),
    lists:sort(lists:append([filelib:wildcard(filename:join(Refs, P))
                             || P <- ["protobuf/**/*.proto", "grpc-proto/**/*.proto",
                                      "googleapis/google/rpc/**/*.proto"]])).

descriptor_bytes_vs_protoc(_Config) ->
    Roots = bpc_protoc_ref:roots(),
    Results = [begin
                   Rel = bpc_protoc_ref:relative(F, Roots),
                   case bpc_protoc_ref:raw_file(Rel) of
                       {error, _} -> skipped;
                       {ok, Ref} ->
                           {ok, Ir} = bpc_ir_compare:ours(Rel),
                           case bpc_gen_descriptor:encode(Ir) of
                               Ref -> same;
                               Ours -> {differ, Rel, byte_size(Ours), byte_size(Ref)}
                           end
                   end
               end || F <- corpus()],
    Differ = [R || {differ, _, _, _} = R <- Results],
    ct:pal("same ~p, skipped ~p, differ ~p~n~p",
           [length([x || same <- Results]), length([x || skipped <- Results]), length(Differ),
            lists:sublist(Differ, 10)]),
    ?assertEqual([], Differ),
    ?assert(length([x || same <- Results]) > 200).

ir_vs_protoc(_Config) ->
    Roots = bpc_protoc_ref:roots(),
    Files = corpus(),
    Results = [{F, bpc_ir_compare:compare(bpc_protoc_ref:relative(F, Roots), full)} || F <- Files],
    Same = [F || {F, ok} <- Results],
    Rejected = [F || {F, {protoc_rejected, _}} <- Results],
    OursRejected = [{F, bpc_diag:format_all(D)} || {F, {ours_rejected, D}} <- Results],
    Diffs = [{F, D} || {F, {diff, D}} <- Results],
    ct:pal("identical ~p, protoc rejected ~p, we rejected ~p, differing ~p",
           [length(Same), length(Rejected), length(OursRejected), length(Diffs)]),
    [ct:pal("we rejected ~ts~n~ts", [F, E]) || {F, E} <- OursRejected],
    [ct:pal("~ts~n~p", [F, lists:sublist(D, 5)]) || {F, D} <- Diffs],
    ?assertEqual([], OursRejected),
    ?assertEqual([], Diffs),
    ?assert(length(Same) > 200).

edition_defaults_vs_protoc(Config) ->
    Refs = bpc_protoc_ref:refs_dir(),
    Out = filename:join(?config(priv_dir, Config), "defaults.binpb"),
    Cmd = lists:flatten([bpc_protoc_ref:protoc(), " -I", Refs, "/protobuf/src",
                         " --edition_defaults_out=", Out,
                         " --edition_defaults_minimum=PROTO2 --edition_defaults_maximum=2026",
                         " google/protobuf/cpp_features.proto 2>&1"]),
    "" = os:cmd(Cmd),
    {ok, Bin} = file:read_file(Out),
    #{defaults := Ds} = bpc_protoc_ref:decode(Bin, 'google.protobuf.FeatureSetDefaults'),
    {ok, #{irs := Irs}, _} = bpc_front:compile([<<"google/protobuf/cpp_features.proto">>],
                                               #{include_paths => bpc_protoc_ref:roots()}),
    Index = bpc_options:index(Irs),
    Ctx = bpc_features:new(Index, Irs),
    Flat = fun(FS) ->
                   Cpp = [maps:remove('$unknowns',
                                      bpc_options:decode_message(<<"pb.CppFeatures">>, B, Index))
                          || {length_delimited, 1000, B} <- maps:get('$unknowns', FS, [])],
                   maps:merge(maps:remove('$unknowns', FS),
                              maps:from_list([{{<<"pb.cpp">>, K}, V} || M <- Cpp, K := V <- M]))
           end,
    ?assert(length(Ds) >= 5),
    [?assertEqual({E, maps:merge(Flat(maps:get(fixed_features, D, #{})),
                                 Flat(maps:get(overridable_features, D, #{})))},
                  {E, bpc_features:defaults(E, Ctx)})
     || #{edition := E} = D <- Ds].
