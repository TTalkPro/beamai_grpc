-module(bg_headers_tests).
-include_lib("eunit/include/eunit.hrl").

%% 接受任意 application/grpc+xxx（§9.5）
content_type_test() ->
    [?assertEqual(Want, bg_headers:parse_content_type(CT))
     || {CT, Want} <- [{<<"application/grpc">>, {ok, <<"proto">>}},
                       {<<"application/grpc+proto">>, {ok, <<"proto">>}},
                       {<<"application/grpc+json">>, {ok, <<"json">>}},
                       {<<"application/grpc+thrift">>, {ok, <<"thrift">>}},
                       {<<"Application/GRPC+Proto; charset=utf-8">>, {ok, <<"proto">>}},
                       {<<"application/grpc+">>, error},
                       {<<"application/grpc-web">>, error},
                       {<<"application/grpc-web+proto">>, error},
                       {<<"application/json">>, error},
                       {undefined, error}]],
    ?assertEqual(<<"application/grpc">>, bg_headers:content_type(<<"proto">>)),
    ?assertEqual(<<"application/grpc+json">>, bg_headers:content_type(<<"json">>)).

%% PROTOCOL-HTTP2.md 示例请求
spec_example_request_test() ->
    Hs = [{<<"grpc-timeout">>, <<"1S">>},
          {<<"content-type">>, <<"application/grpc+proto">>},
          {<<"grpc-encoding">>, <<"gzip">>},
          {<<"authorization">>, <<"Bearer y235.wef315yfh138vh31hv93hv8h3v">>}],
    {ok, R} = bg_headers:parse_request(Hs),
    ?assertMatch(#{subtype := <<"proto">>, encoding := <<"gzip">>, accept_encoding := [],
                   metadata := [{<<"authorization">>, <<"Bearer y235.wef315yfh138vh31hv93hv8h3v">>}],
                   user_agent := undefined}, R),
    Left = bg_timeout:remaining(maps:get(deadline, R)),
    ?assert(Left > 900 andalso Left =< 1000).

%% PROTOCOL-HTTP2.md 示例响应：headers + trailers
spec_example_response_test() ->
    {ok, Info} = bg_headers:parse_response(200, [{<<"grpc-encoding">>, <<"gzip">>},
                                                 {<<"content-type">>, <<"application/grpc+proto">>}]),
    ?assertMatch(#{subtype := <<"proto">>, encoding := <<"gzip">>}, Info),
    %% 示例里的 trace-proto-bin 值不是合法 base64：丢掉这一项，调用照样成功
    ?assertMatch({ok, _}, bg_headers:parse_trailers([{<<"grpc-status">>, <<"0">>},
                                                    {<<"trace-proto-bin">>, <<"jher831yy13JHy3hc">>}], 200)).

not_grpc_test() ->
    ?assertEqual({error, {http, 415}}, bg_headers:parse_request([{<<"content-type">>, <<"application/json">>}])),
    ?assertEqual({error, {http, 415}}, bg_headers:parse_request([])).

%% 不认识的 grpc-encoding：unimplemented，trailers 带 accept-encoding（§9.6）
unknown_encoding_test() ->
    {error, E, Extra} = bg_headers:parse_request([{<<"content-type">>, <<"application/grpc">>},
                                                  {<<"grpc-encoding">>, <<"snappy">>}]),
    ?assertMatch(#{status := unimplemented}, E),
    ?assertEqual([{<<"grpc-accept-encoding">>, bg_compress:accept_header()}], Extra),
    %% 客户端收到不认识的编码：internal
    ?assertMatch({error, #{status := internal}},
                 bg_headers:parse_response(200, [{<<"content-type">>, <<"application/grpc">>},
                                                 {<<"grpc-encoding">>, <<"snappy">>}])).

bad_timeout_test() ->
    ?assertMatch({error, #{status := internal}, []},
                 bg_headers:parse_request([{<<"content-type">>, <<"application/grpc">>},
                                           {<<"grpc-timeout">>, <<"123456789S">>}])).

%% 请求头大小上限（§9.7）
header_size_test() ->
    Big = [{<<"content-type">>, <<"application/grpc">>}, {<<"x">>, binary:copy(<<"a">>, 9000)}],
    ?assertMatch({error, #{status := resource_exhausted}, []}, bg_headers:parse_request(Big)),
    ?assertMatch({ok, _}, bg_headers:parse_request(Big, #{max_header_size => infinity})),
    ?assertEqual(8192, bg_headers:default_max_header_size()).

request_headers_test() ->
    D = bg_timeout:deadline(1000),
    Hs = bg_headers:request_headers(#{deadline => D, encoding => <<"gzip">>, user_agent => <<"ua">>,
                                      message_type => <<"pkg.Req">>,
                                      metadata => [{<<"k">>, <<"v">>}, {<<"x-bin">>, <<1, 2>>}]}),
    %% grpc-timeout 紧跟伪头，自定义 metadata 在最后
    ?assertMatch([{<<"grpc-timeout">>, _}, {<<"te">>, <<"trailers">>},
                  {<<"content-type">>, <<"application/grpc">>}, {<<"grpc-encoding">>, <<"gzip">>},
                  {<<"grpc-accept-encoding">>, _}, {<<"user-agent">>, <<"ua">>},
                  {<<"grpc-message-type">>, <<"pkg.Req">>}, {<<"k">>, <<"v">>}, {<<"x-bin">>, <<"AQI">>}], Hs),
    %% 没有 deadline 就不发 grpc-timeout，也不加缺省超时（§9.1）
    Hs2 = bg_headers:request_headers(#{}),
    ?assertNot(lists:keymember(<<"grpc-timeout">>, 1, Hs2)),
    ?assertNot(lists:keymember(<<"grpc-encoding">>, 1, Hs2)),
    ?assertEqual({<<"user-agent">>, beamai_grpc:user_agent()}, lists:keyfind(<<"user-agent">>, 1, Hs2)),
    %% 往返
    {ok, R} = bg_headers:parse_request(Hs),
    ?assertMatch(#{encoding := <<"gzip">>, user_agent := <<"ua">>, message_type := <<"pkg.Req">>,
                   metadata := [{<<"k">>, <<"v">>}, {<<"x-bin">>, <<1, 2>>}]}, R),
    ?assertEqual(bg_compress:names(), maps:get(accept_encoding, R)),
    ?assertError({bg_metadata, _}, bg_headers:request_headers(#{metadata => [{<<"grpc-x">>, <<"v">>}]})).

%% 服务端响应不带 user-agent（§9.4）
response_headers_test() ->
    Hs = bg_headers:response_headers(#{subtype => <<"json">>, metadata => [{<<"m">>, <<"1">>}]}),
    ?assertNot(lists:keymember(<<"user-agent">>, 1, Hs)),
    ?assertMatch([{<<"content-type">>, <<"application/grpc+json">>}, {<<"grpc-accept-encoding">>, _},
                  {<<"m">>, <<"1">>}], Hs),
    {ok, Info} = bg_headers:parse_response(200, Hs),
    ?assertMatch(#{subtype := <<"json">>, encoding := <<"identity">>, metadata := [{<<"m">>, <<"1">>}]}, Info).

trailers_test() ->
    ?assertEqual([{<<"grpc-status">>, <<"0">>}], bg_headers:trailers(#{status => ok})),
    T = bg_headers:trailers(#{status => not_found, message => <<"没有 100%"/utf8>>, trailers => [{<<"t">>, <<"1">>}]}),
    ?assertEqual([{<<"grpc-status">>, <<"5">>}, {<<"grpc-message">>, <<"%E6%B2%A1%E6%9C%89 100%25">>},
                  {<<"t">>, <<"1">>}], T),
    ?assertEqual({error, #{status => not_found, message => <<"没有 100%"/utf8>>, trailers => [{<<"t">>, <<"1">>}]}},
                 bg_headers:parse_trailers(T, 200)),
    ?assertEqual({ok, [{<<"t">>, <<"1">>}]},
                 bg_headers:parse_trailers(bg_headers:trailers(#{status => ok, trailers => [{<<"t">>, <<"1">>}]}), 200)).

%% Trailers-Only：立即失败（§9.4）
trailers_only_test() ->
    Hs = bg_headers:trailers_only(<<"proto">>, #{status => unimplemented, message => <<"nope">>},
                                  [{<<"grpc-accept-encoding">>, <<"identity">>}]),
    ?assertEqual([{<<"content-type">>, <<"application/grpc">>}, {<<"grpc-accept-encoding">>, <<"identity">>},
                  {<<"grpc-status">>, <<"12">>}, {<<"grpc-message">>, <<"nope">>}], Hs),
    ?assertMatch({error, #{status := unimplemented, message := <<"nope">>}}, bg_headers:parse_trailers(Hs, 200)).

%% 非 200（§9.8）
http_status_test() ->
    ?assertMatch({error, #{status := unavailable}}, bg_headers:parse_response(503, [])),
    ?assertMatch({error, #{status := unimplemented}}, bg_headers:parse_response(404, [{<<"content-type">>, <<"text/html">>}])),
    ?assertMatch({error, #{status := unknown}}, bg_headers:parse_response(500, [])),
    %% 有 grpc-status 时以它为准
    ?assertMatch({error, #{status := resource_exhausted}},
                 bg_headers:parse_response(503, [{<<"grpc-status">>, <<"8">>}])),
    ?assertMatch({error, #{status := unknown}},
                 bg_headers:parse_response(200, [{<<"content-type">>, <<"text/html">>}])).
