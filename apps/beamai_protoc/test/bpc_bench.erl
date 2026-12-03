-module(bpc_bench).
-moduledoc """
M4-10 基准（结果记在 designs/bench-protobuf.md）。不是测试套件，手工跑：

```
rebar3 as test compile
erl -noshell -pa _build/test/lib/*/ebin -pa _build/test/lib/*/test -eval 'bpc_bench:run(), halt().'
```

1. 生成：`unittest_enormous_descriptor.proto` 的编译 + 生成时间、生成代码行数、beam 大小，
   以及 descriptor.proto（最大的自举模块）的同样数据；gpb 生成同一文件做对照。
2. 吞吐：`test/interop` 里的消息，我们与 gpb 生成的代码各自编码 / 解码，单进程每秒次数。
""".

-export([run/0, generation/0, throughput/0]).

run() ->
    generation(),
    throughput().

%%--------------------------------------------------------------------

generation() ->
    Refs = bpc_protoc_ref:refs_dir(),
    Inc = filename:join(Refs, "protobuf/src"),
    [gen_one(Inc, F) || F <- [<<"google/protobuf/unittest_enormous_descriptor.proto">>,
                              <<"google/protobuf/descriptor.proto">>]],
    ok.

gen_one(Inc, File) ->
    Tmp = tmp(),
    {T1, {ok, Result, _}} = timer:tc(fun() -> bpc_front:compile([File], #{include_paths => [Inc]}) end),
    {T2, #{module := Mod, erl := Erl}} =
        timer:tc(fun() -> bpc_gen_erl:generate(File, Result, #{module_name_suffix => "_bench"}) end),
    Src = filename:join(Tmp, atom_to_list(Mod) ++ ".erl"),
    ok = file:write_file(Src, Erl),
    {T3, {ok, Mod, Beam}} = timer:tc(fun() -> compile:file(Src, [binary]) end),
    Lines = length(binary:matches(iolist_to_binary(Erl), <<"\n">>)),
    {G1, {ok, GMod, GBeam}} =
        timer:tc(fun() -> gpb_compile:file(filename:join(Inc, binary_to_list(File)),
                                           [binary, maps, strings_as_binaries, use_packages,
                                            {module_name_suffix, "_gpbbench"}, {i, Inc}]) end),
    _ = GMod,
    io:format("~ts~n  ours: front ~.2f s, generate ~.2f s, erlc ~.2f s; ~b lines, beam ~b KiB~n"
              "  gpb:  generate+compile ~.2f s; beam ~b KiB~n",
              [File, T1 / 1.0e6, T2 / 1.0e6, T3 / 1.0e6, Lines, byte_size(Beam) div 1024,
               G1 / 1.0e6, byte_size(GBeam) div 1024]),
    file:del_dir_r(Tmp).

%%--------------------------------------------------------------------

throughput() ->
    Dir = filename:join(filename:dirname(code:which(?MODULE)), "interop"),
    Files = [<<"interop_p3dep.proto">>, <<"interop_p2.proto">>, <<"interop_p3.proto">>],
    {ok, Result, _} = bpc_front:compile(Files, #{include_paths => [Dir]}),
    Tmp = tmp(),
    [begin
         #{module := M, erl := Erl} = bpc_gen_erl:generate(F, Result, #{module_name_suffix => "_bench"}),
         Src = filename:join(Tmp, atom_to_list(M) ++ ".erl"),
         ok = file:write_file(Src, Erl),
         {ok, M, B} = compile:file(Src, [binary]),
         {module, M} = code:load_binary(M, Src, B),
         {ok, G, GB} = gpb_compile:file(filename:join(Dir, binary_to_list(F)),
                                        [binary, maps, strings_as_binaries, use_packages,
                                         {module_name_suffix, "_gpbbench"}, {i, Dir}]),
         {module, G} = code:load_binary(G, "gpb", GB)
     end || F <- Files],
    file:del_dir_r(Tmp),
    Cases = [{"p3.Scalars (all scalar types)", interop_p3_bench, interop_p3_gpbbench, 'interop.p3.Scalars', scalars()},
             {"p3.Lists (packed, 1000 elems each)", interop_p3_bench, interop_p3_gpbbench, 'interop.p3.Lists', lists()},
             {"p3.Holder (maps + nesting)", interop_p3_bench, interop_p3_gpbbench, 'interop.p3.Holder', holder()},
             {"p2.Tree (groups, oneof, 4 levels)", interop_p2_bench, interop_p2_gpbbench, 'interop.p2.Tree', tree(4)}],
    io:format("~n~-38s ~12s ~12s ~12s ~12s ~8s~n",
              ["message", "enc ours/s", "enc gpb/s", "dec ours/s", "dec gpb/s", "bytes"]),
    [begin
         Bin = iolist_to_binary(M:encode_msg(Msg, Name)),
         EO = rate(fun() -> iolist_to_binary(M:encode_msg(Msg, Name)) end),
         EG = rate(fun() -> G:encode_msg(Msg, Name) end),
         DO = rate(fun() -> M:decode_msg(Bin, Name) end),
         DG = rate(fun() -> G:decode_msg(Bin, Name) end),
         io:format("~-38s ~12b ~12b ~12b ~12b ~8b~n", [Label, EO, EG, DO, DG, byte_size(Bin)])
     end || {Label, M, G, Name, Msg} <- Cases],
    ok.

%% 跑满约 1 秒，返回每秒次数
rate(F) ->
    _ = [F() || _ <- lists:seq(1, 100)],
    rate(F, 100).

rate(F, N) ->
    {T, _} = timer:tc(fun() -> loop(F, N) end),
    case T < 1000000 of
        true -> rate(F, N * 2);
        false -> round(N * 1.0e6 / T)
    end.

loop(_F, 0) -> ok;
loop(F, N) -> F(), loop(F, N - 1).

tmp() ->
    D = filename:join("/tmp", "bpc_bench_" ++ os:getpid()),
    ok = filelib:ensure_path(D),
    D.

scalars() ->
    #{f_double => 3.14159, f_float => 2.5, f_int32 => -123456, f_int64 => 1 bsl 40,
      f_uint32 => 4000000000, f_uint64 => 1 bsl 60, f_sint32 => -77, f_sint64 => -(1 bsl 50),
      f_fixed32 => 123, f_fixed64 => 1 bsl 33, f_sfixed32 => -5, f_sfixed64 => -(1 bsl 35),
      f_bool => true, f_string => <<"hello, protobuf 你好">>, f_bytes => <<1, 2, 3, 4, 5, 6, 7, 8>>,
      f_mood => 'HAPPY', o_int32 => 0, o_string => <<"x">>,
      point => #{x => 1, y => 2, level => 'HIGH'}}.

lists() ->
    S = lists:seq(1, 1000),
    #{r_int32 => S, r_uint64 => [X * 1000003 || X <- S], r_sint32 => [-X || X <- S],
      r_sfixed64 => S, r_float => [X / 4 || X <- S], r_double => [X / 3 || X <- S],
      r_bool => [X rem 2 =:= 0 || X <- S]}.

holder() ->
    #{value => {m, scalars()},
      by_name => maps:from_list([{integer_to_binary(I), #{f_int32 => I, f_string => <<"v">>}} || I <- lists:seq(1, 20)]),
      points => maps:from_list([{I, #{x => I, y => -I}} || I <- lists:seq(1, 20)]),
      labels => maps:from_list([{integer_to_binary(I), <<"label">>} || I <- lists:seq(1, 20)]),
      next => #{value => {i, 7}, lists => #{r_int32 => lists:seq(1, 50)}}}.

tree(0) -> #{name => <<"leaf">>, kind => {leaf, 1}};
tree(D) ->
    #{name => <<"node">>, children => [tree(D - 1), tree(D - 1)], kind => {label, <<"l">>},
      counts => #{<<"a">> => 1, <<"b">> => 2}}.
