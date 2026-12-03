-module(bg_status_tests).
-include_lib("eunit/include/eunit.hrl").

codes_test() ->
    ?assertEqual(17, length(bg_status:all())),
    [?assertEqual(S, bg_status:from_int(bg_status:to_int(S))) || S <- bg_status:all()],
    ?assertEqual(lists:seq(0, 16), [bg_status:to_int(S) || S <- bg_status:all()]),
    ?assertEqual(unknown, bg_status:from_int(17)),
    ?assertEqual(unknown, bg_status:from_int(-1)),
    ?assertEqual(<<"UNAVAILABLE">>, bg_status:name(unavailable)).

header_test() ->
    ?assertEqual(<<"0">>, bg_status:to_header(ok)),
    ?assertEqual(<<"14">>, bg_status:to_header(unavailable)),
    ?assertEqual({ok, unavailable}, bg_status:from_header(<<"14">>)),
    ?assertEqual({ok, unknown}, bg_status:from_header(<<"99">>)),
    ?assertEqual(error, bg_status:from_header(<<"">>)),
    ?assertEqual(error, bg_status:from_header(<<"1a">>)),
    ?assertEqual(error, bg_status:from_header(<<"-1">>)).

%% http-grpc-status-mapping.md
http_test() ->
    [?assertEqual(Want, bg_status:from_http(H))
     || {H, Want} <- [{100, skip}, {199, skip}, {400, internal}, {401, unauthenticated},
                      {403, permission_denied}, {404, unimplemented}, {429, unavailable},
                      {502, unavailable}, {503, unavailable}, {504, unavailable},
                      {200, unknown}, {500, unknown}, {418, unknown}]].

%% PROTOCOL-HTTP2.md "Errors"
rst_stream_test() ->
    Table = [{0, internal}, {1, internal}, {2, internal}, {3, internal}, {4, internal}, {5, none},
             {6, internal}, {7, unavailable}, {8, cancelled}, {9, internal}, {10, internal},
             {11, resource_exhausted}, {12, permission_denied}],
    [?assertEqual(Want, bg_status:from_rst_stream(Code, server)) || {Code, Want} <- Table],
    ?assertEqual(unavailable, bg_status:from_rst_stream(refused_stream, server)),
    ?assertEqual(cancelled, bg_status:from_rst_stream(cancel, client)),
    ?assertEqual(none, bg_status:from_rst_stream(stream_closed, server)),
    ?assertEqual(resource_exhausted, bg_status:from_rst_stream(enhance_your_calm, server)).

never_generated_test() ->
    ?assertEqual(7, length(bg_status:never_generated())),
    ?assert(lists:all(fun bg_status:is_status/1, bg_status:never_generated())),
    ?assertNot(lists:member(unavailable, bg_status:never_generated())).
