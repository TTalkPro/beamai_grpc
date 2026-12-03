-module(bg_codec_tests).
-moduledoc "编解码器。本模块自己也是一个 `bg_codec`（subtype `x-erl`：term_to_binary）。".
-include_lib("eunit/include/eunit.hrl").
-behaviour(bg_codec).

-export([content_subtype/0, encode/2, decode/2]).

content_subtype() -> <<"x-erl">>.
encode(Msg, _) -> {ok, term_to_binary(Msg)}.
decode(Bin, _) -> {ok, binary_to_term(Bin, [safe])}.

-define(T, 'google.rpc.Status').
msg() -> #{code => 5, message => <<"日本"/utf8>>, details => []}.

lookup_test() ->
    ?assertEqual({ok, bg_codec_proto}, bg_codec:lookup(<<"proto">>)),
    ?assertEqual({ok, bg_codec_json}, bg_codec:lookup(<<"json">>)),
    ?assertEqual({ok, bg_codec_proto}, bg_codec:lookup(<<"PROTO">>)),
    ?assertEqual(error, bg_codec:lookup(<<"x-erl">>)),
    ?assertEqual({ok, ?MODULE}, bg_codec:lookup(<<"x-erl">>, [?MODULE])),
    ?assertEqual(error, bg_codec:lookup(<<"thrift">>, [?MODULE])).

proto_test() ->
    [begin
         {ok, Bin} = bg_codec:encode(bg_codec_proto, msg(), Ctx),
         ?assertEqual({ok, msg()}, bg_codec:decode(bg_codec_proto, iolist_to_binary(Bin), Ctx))
     end || Ctx <- [#{type => ?T}, #{type => ?T, pb_module => google_rpc_status_pb}]].

json_test() ->
    [begin
         {ok, Json} = bg_codec:encode(bg_codec_json, msg(), Ctx),
         ?assertEqual(#{<<"code">> => 5, <<"message">> => <<"日本"/utf8>>}, json:decode(iolist_to_binary(Json))),
         ?assertEqual({ok, msg()}, bg_codec:decode(bg_codec_json, iolist_to_binary(Json), Ctx))
     end || Ctx <- [#{type => ?T}, #{type => ?T, pb_module => google_rpc_status_pb}]].

custom_test() ->
    {ok, Bin} = bg_codec:encode(?MODULE, {any, term}, #{type => x}),
    ?assertEqual({ok, {any, term}}, bg_codec:decode(?MODULE, Bin, #{type => x})).

%% 解不开 / 编不了：internal，不抛异常
errors_test() ->
    [?assertMatch({error, #{status := internal}}, bg_codec:decode(bg_codec_proto, <<255, 255, 255>>, Ctx))
     || Ctx <- [#{type => ?T}, #{type => ?T, pb_module => google_rpc_status_pb}]],
    ?assertMatch({error, #{status := internal}}, bg_codec:decode(bg_codec_json, <<"{">>, #{type => ?T})),
    ?assertMatch({error, #{status := internal}}, bg_codec:encode(bg_codec_proto, #{code => <<"x">>},
                                                                  #{type => ?T, pb_module => google_rpc_status_pb})),
    ?assertMatch({error, #{status := internal}}, bg_codec:decode(bg_codec_proto, <<>>, #{type => 'no.such.Type'})).

%% 方法的 pb_module 是服务所在文件的模块，消息类型可能定义在它 import 的文件里
pb_for_test() ->
    ?assertEqual(google_rpc_status_pb, bg_codec:pb_for(google_rpc_status_pb, ?T)),
    ?assertEqual(google_protobuf_any_pb, bg_codec:pb_for(google_rpc_status_pb, 'google.protobuf.Any')),
    Any = #{type_url => <<"x/y">>, value => <<1, 2>>},
    Ctx = #{type => 'google.protobuf.Any', pb_module => google_rpc_status_pb},
    {ok, Bin} = bg_codec:encode(bg_codec_proto, Any, Ctx),
    ?assertEqual({ok, Any}, bg_codec:decode(bg_codec_proto, iolist_to_binary(Bin), Ctx)),
    {ok, Json} = bg_codec:encode(bg_codec_json, Any#{type_url => <<"type.googleapis.com/google.protobuf.Empty">>,
                                                      value => <<>>}, Ctx),
    ?assertMatch({ok, #{type_url := _}}, bg_codec:decode(bg_codec_json, iolist_to_binary(Json), Ctx)).
