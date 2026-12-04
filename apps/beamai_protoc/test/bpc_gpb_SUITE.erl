-module(bpc_gpb_SUITE).
-moduledoc """
与 gpb 对拍（M4-09）：同一组 proto2 / proto3 文件（`test/interop/*.proto`），
我们和 gpb（test 档依赖）分别生成代码；PropEr 按我们的模型随机构造消息，
四种组合（我们编 / gpb 编 × 我们解 / gpb 解）解出来的结果必须相同。

只比较两边都支持的语义：未知字段、扩展不比；gpb 的 map 表示选项与我们一致
（maps、strings_as_binaries、oneof 用 `{Field, Value}`）。唯一的表示差别是 group：
gpb 用 group 的类型名作键（`'Item'`），我们与 protoc 的 descriptor 一样用小写的字段名
（`item`），送给 gpb 和从 gpb 拿回时按模型换名；gpb 也不把 group 当独立消息，只测它列出的消息。
""".
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("proper/include/proper.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([roundtrip/1, text_roundtrip/1]).

-define(FILES, [<<"interop_p3dep.proto">>, <<"interop_p2.proto">>, <<"interop_p3.proto">>]).
-define(NUMTESTS, 300).

all() -> [roundtrip, text_roundtrip].

init_per_suite(Config) ->
    Dir = interop_dir(),
    {ok, Result, _} = bpc_front:compile(?FILES, #{include_paths => [Dir]}),
    Priv = ?config(priv_dir, Config),
    Models = [begin
                  #{module := Mod, erl := Erl} = bpc_gen_erl:generate(F, Result, #{}),
                  load(Priv, Mod, Erl),
                  ok = bpb_registry:register(Mod),
                  {ok, GMod, Code} = gpb_compile:file(
                                       filename:join(Dir, binary_to_list(F)),
                                       [binary, maps, strings_as_binaries, use_packages,
                                        {module_name_suffix, "_gpb"}, {i, Dir}]),
                  {module, GMod} = code:load_binary(GMod, atom_to_list(GMod) ++ ".erl", Code),
                  {Mod, GMod, bpc_gen_erl:model(F, Result, #{descriptor => none})}
              end || F <- ?FILES],
    [{models, Models} | Config].

end_per_suite(_Config) ->
    ok.

interop_dir() ->
    filename:join(filename:dirname(code:which(?MODULE)), "interop").

load(Priv, Mod, Erl) ->
    Src = filename:join(Priv, atom_to_list(Mod) ++ ".erl"),
    ok = file:write_file(Src, Erl),
    {ok, Mod, Bin} = compile:file(Src, [binary, return_errors]),
    {module, Mod} = code:load_binary(Mod, Src, Bin).

%%--------------------------------------------------------------------

roundtrip(Config) ->
    Models = ?config(models, Config),
    Index = index(Models),
    Bad = [{Name, R}
           || {Mod, GMod, #{messages := Msgs}} <- Models,
              #{name := Name, map_entry := false} <- Msgs,
              lists:member(Name, GMod:get_msg_names()),
              R <- [proper:quickcheck(prop(Mod, GMod, Name, Index),
                                      [{numtests, ?NUMTESTS}, long_result, quiet])],
              R =/= true],
    [ct:pal("~p:~n~p", [N, R]) || {N, R} <- Bad],
    ?assertEqual([], [N || {N, _} <- Bad]).

prop(Mod, GMod, Name, Index) ->
    ?FORALL(Msg, msg(Name, 3, Index),
            begin
                B1 = iolist_to_binary(Mod:encode_msg(Msg, Name)),
                B2 = iolist_to_binary(GMod:encode_msg(gpb_names(to, Msg, Name, Index), Name)),
                Ds = [Mod:decode_msg(B1, Name), Mod:decode_msg(B2, Name),
                      gpb_names(from, GMod:decode_msg(B1, Name), Name, Index),
                      gpb_names(from, GMod:decode_msg(B2, Name), Name, Index)],
                case lists:usort(Ds) of
                    [_] -> true;
                    _ -> ct:pal("~p~nmsg ~p~nours/ours ~p~nours/gpb ~p~ngpb/ours ~p~ngpb/gpb ~p",
                                [Name, Msg | Ds]),
                         false
                end
            end).

%% 文本格式往返：to_text 再 from_text 得到与二进制往返相同的消息（多行与单行两种输出）
text_roundtrip(Config) ->
    Models = ?config(models, Config),
    Index = index(Models),
    Bad = [{Name, R}
           || {Mod, GMod, #{messages := Msgs}} <- Models,
              #{name := Name, map_entry := false} <- Msgs,
              lists:member(Name, GMod:get_msg_names()),
              R <- [proper:quickcheck(text_prop(Mod, Name, Index),
                                      [{numtests, ?NUMTESTS}, long_result, quiet])],
              R =/= true],
    [ct:pal("~p:~n~p", [N, R]) || {N, R} <- Bad],
    ?assertEqual([], [N || {N, _} <- Bad]).

text_prop(Mod, Name, Index) ->
    ?FORALL(Msg, msg(Name, 3, Index),
            begin
                Canon = Mod:decode_msg(iolist_to_binary(Mod:encode_msg(Msg, Name)), Name),
                T1 = iolist_to_binary(Mod:to_text(Canon, Name)),
                T2 = iolist_to_binary(Mod:to_text(Canon, Name, [single_line])),
                Back = [Mod:from_text(T, Name) || T <- [T1, T2]],
                case lists:usort([Canon | Back]) of
                    [_] -> true;
                    _ -> ct:pal("~p~ncanon ~p~ntext ~ts~nback ~p", [Name, Canon, T1, Back]),
                         false
                end
            end).

%% group 字段换名：to（我们 → gpb：item → 'Item'）/ from（gpb → 我们）
gpb_names(Dir, Msg, Name, #{msgs := Msgs} = I) ->
    #{fields := Fs, oneofs := Oneofs} = maps:get(Name, Msgs),
    Plain = lists:foldl(fun(F, Acc) -> rename(Dir, F, Acc, I) end, Msg,
                        [F || #{oneof := none} = F <- Fs]),
    oneofs(Plain, Dir, Oneofs, I).

oneofs(Msg, Dir, Oneofs, I) ->
    lists:foldl(fun({O, OFs}, Acc) ->
                        case Acc of
                            #{O := {FN, V}} ->
                                case lists:keyfind(FN, 1, [{N, F} || #{name := N} = F <- OFs]) of
                                    {_, #{msg := {_, T}}} -> Acc#{O := {FN, gpb_names(Dir, V, T, I)}};
                                    _ -> Acc
                                end;
                            #{} -> Acc
                        end
                end, Msg, Oneofs).

rename(Dir, #{name := N, kind := K} = F, Msg, I) ->
    {From, To} = case K of
                     group ->
                         {_, T} = maps:get(msg, F),
                         Short = binary_to_atom(lists:last(binary:split(atom_to_binary(T), <<".">>, [global]))),
                         case Dir of to -> {N, Short}; from -> {Short, N} end;
                     _ -> {N, N}
                 end,
    case maps:take(From, Msg) of
        error -> Msg;
        {V, Rest} -> Rest#{To => sub(Dir, F, V, I)}
    end.

sub(Dir, #{kind := map, value := #{msg := {_, T}}}, V, I) ->
    maps:map(fun(_, X) -> gpb_names(Dir, X, T, I) end, V);
sub(Dir, #{repeated := true, msg := {_, T}}, V, I) ->
    [gpb_names(Dir, X, T, I) || X <- V];
sub(Dir, #{msg := {_, T}}, V, I) ->
    gpb_names(Dir, V, T, I);
sub(_Dir, _F, V, _I) ->
    V.

%%--------------------------------------------------------------------
%% 随机消息生成（按我们的模型）

index(Models) ->
    #{msgs => maps:from_list([{N, M} || {_, _, #{messages := Ms}} <- Models, #{name := N} = M <- Ms]),
      enums => maps:from_list([{F, E} || {_, _, #{enum_refs := Es}} <- Models, {F, E} <- maps:to_list(Es)])}.

msg(Name, Depth, #{msgs := Msgs} = I) ->
    #{fields := Fs, oneofs := Oneofs} = maps:get(Name, Msgs),
    Plain = [F || #{oneof := none} = F <- Fs],
    ?LET({Kvs, Os},
         {[field(F, Depth, I) || F <- Plain], [oneof(O, OFs, Depth, I) || {O, OFs} <- Oneofs]},
         maps:from_list([KV || {ok, KV} <- Kvs ++ Os])).

field(#{name := N, kind := map, key := K, value := V}, Depth, I) ->
    case Depth =< 0 andalso is_msg(V) of
        true -> {ok, {N, #{}}};
        false -> ?LET(L, short_list({value(K, Depth, I), value(V, Depth - 1, I)}),
                      {ok, {N, maps:from_list(L)}})
    end;
field(#{name := N, repeated := true} = F, Depth, I) ->
    case Depth =< 0 andalso is_msg(F) of
        true -> {ok, {N, []}};
        false -> ?LET(L, short_list(value(F, Depth - 1, I)), {ok, {N, L}})
    end;
field(#{name := N, required := true} = F, Depth, I) ->
    ?LET(V, value(F, Depth - 1, I), {ok, {N, V}});
field(#{name := N} = F, Depth, I) ->
    case Depth =< 0 andalso is_msg(F) of
        true -> none;
        false -> oneof([none, ?LET(V, value(F, Depth - 1, I), {ok, {N, V}})])
    end.

oneof(O, OFs, Depth, I) ->
    Choices = [F || F <- OFs, not (Depth =< 0 andalso is_msg(F))],
    oneof([none | [?LET(V, value(F, Depth - 1, I), {ok, {O, {FN, V}}}) || #{name := FN} = F <- Choices]]).

is_msg(#{kind := K}) -> K =:= message orelse K =:= group.

short_list(G) -> ?LET(N, range(0, 4), vector(N, G)).

value(#{kind := scalar, type := T}, _Depth, _I) -> scalar(T);
value(#{kind := enum, enum := E}, _Depth, #{enums := Es}) ->
    #{values := Vs, closed := Closed} = maps:get(E, Es),
    Known = elements(lists:usort([A || {A, _} <- Vs])),
    case Closed of
        true -> Known;
        false -> frequency([{9, Known}, {1, range(100, 200)}])
    end;
value(#{msg := {_, N}}, Depth, I) ->
    msg(N, Depth, I).

scalar(int32) -> int(-2147483648, 2147483647);
scalar(sint32) -> int(-2147483648, 2147483647);
scalar(sfixed32) -> int(-2147483648, 2147483647);
scalar(int64) -> int(-9223372036854775808, 9223372036854775807);
scalar(sint64) -> int(-9223372036854775808, 9223372036854775807);
scalar(sfixed64) -> int(-9223372036854775808, 9223372036854775807);
scalar(uint32) -> int(0, 4294967295);
scalar(fixed32) -> int(0, 4294967295);
scalar(uint64) -> int(0, 18446744073709551615);
scalar(fixed64) -> int(0, 18446744073709551615);
scalar(bool) -> boolean();
%% float：取 float32 能精确表示的值，外加特殊值
scalar(float) -> frequency([{8, ?LET(X, integer(-1000000, 1000000), X / 8)},
                            {1, elements([infinity, '-infinity', nan])}]);
scalar(double) -> frequency([{8, float()}, {1, elements([infinity, '-infinity', nan])}]);
scalar(string) -> frequency([{6, ?LET(L, list(oneof([range(32, 126), range(16#4E00, 16#4E40),
                                                      range(16#1F600, 16#1F610)])),
                                     unicode:characters_to_binary(L))},
                             {1, ?LET(N, len_edge(), binary:copy(<<"a">>, N))}]);
scalar(bytes) -> frequency([{6, binary()}, {1, ?LET(N, len_edge(), binary(N))}]).

%% 整数：一半取全范围，一半取 varint 各字节数的边界（2^7k ± 1）与它们的相反数，
%% 覆盖解码的函数头快速子句（1～2 字节）与展开的 '$dv'（3～10 字节）
int(Lo, Hi) ->
    Edges = lists:usort([V || K <- lists:seq(1, 9), B <- [1 bsl (7 * K)], D <- [-1, 0, 1],
                              S <- [1, -1], V <- [S * (B + D)], V >= Lo, V =< Hi] ++ [0, Lo, Hi]),
    frequency([{1, integer(Lo, Hi)}, {1, elements(Edges)}]).

%% 长度前缀 1 / 2 / 3 字节的边界
len_edge() -> elements([127, 128, 129, 16383, 16384, 16385]).
