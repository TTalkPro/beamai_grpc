-module(prop_bg).
-moduledoc "公共库的性质测试（grpc-common.md §8）：timeout、百分号编码、metadata、拆帧。".
-include_lib("proper/include/proper.hrl").

-compile([export_all, nowarn_export_all]).

%% 编码后最多 8 位；解码不短于原值；误差小于所选单位；8 位纳秒以内精确
prop_timeout_roundtrip() ->
    ?FORALL(Ns, oneof([range(0, 200000000), range(0, 1 bsl 40), range(0, 1 bsl 62)]),
            begin
                V = bg_timeout:encode(Ns, nanosecond),
                {ok, Back} = bg_timeout:decode(V),
                Unit = case binary:last(V) of
                           $n -> 1; $u -> 1000; $m -> 1000000; $S -> 1000000000;
                           $M -> 60000000000; $H -> 3600000000000
                       end,
                byte_size(V) - 1 =< 8
                    andalso Back >= Ns
                    andalso Back - Ns < Unit
                    andalso (Ns > 99999999 orelse Back =:= Ns)
            end).

%% 任意字节往返；编码结果只含合法字符
prop_message_roundtrip() ->
    ?FORALL(B, binary(),
            begin
                E = bg_message:encode(B),
                bg_message:decode(E) =:= B
                    andalso lists:all(fun(C) -> C >= 16#20 andalso C =< 16#7E end, binary_to_list(E))
            end).

%% 任意字节都能解码、不抛异常
prop_message_decode_total() ->
    ?FORALL(B, binary(), is_binary(bg_message:decode(B))).

key() ->
    ?LET({Head, Tail, Bin},
         {elements("abcxyz0"), list(elements("abcdefghijklmnopqrstuvwxyz0123456789_-.")), boolean()},
         begin
             K = list_to_binary([$x, Head | Tail]),
             case Bin of
                 true -> <<K/binary, "-bin">>;
                 false -> K
             end
         end).

ascii_value() ->
    ?LET(L, list(range(16#21, 16#7E)), list_to_binary(L)).

entry() ->
    ?LET(K, key(),
         case bg_metadata:is_binary_key(K) of
             true -> {K, binary()};
             false -> {K, ascii_value()}
         end).

%% metadata → wire → metadata 不变（顺序、重复键都保留）；size 与 wire 一致
prop_metadata_roundtrip() ->
    ?FORALL(Md, list(entry()),
            begin
                Hs = bg_metadata:to_headers(Md),
                bg_metadata:from_headers(Hs) =:= Md
                    andalso bg_metadata:size(Md) =:= bg_metadata:wire_size(Hs)
            end).

%% 任意消息序列、任意切块方式（含压缩），拆出来的消息相同
prop_frame_chunking() ->
    ?FORALL({Msgs, Cuts, Gzip}, {list(binary()), list(range(1, 64)), boolean()},
            begin
                Opts = case Gzip of true -> #{compress => <<"gzip">>}; false -> #{} end,
                Wire = iolist_to_binary([F || M <- Msgs, {ok, F} <- [bg_frame:encode(M, Opts)]]),
                St0 = bg_frame:new(case Gzip of true -> #{encoding => <<"gzip">>}; false -> #{} end),
                {Got, St} = feed(Wire, Cuts, St0, []),
                Got =:= Msgs andalso bg_frame:finish(St) =:= ok
            end).

feed(<<>>, _Cuts, St, Acc) -> {Acc, St};
feed(Bin, Cuts, St, Acc) ->
    {N, Rest} = case Cuts of
                    [C | R] -> {C, R ++ [C]};
                    [] -> {byte_size(Bin), []}
                end,
    Take = min(N, byte_size(Bin)),
    <<Chunk:Take/binary, More/binary>> = Bin,
    {ok, Ms, St1} = bg_frame:push(Chunk, St),
    feed(More, Rest, St1, Acc ++ Ms).
