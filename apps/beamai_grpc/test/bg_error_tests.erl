-module(bg_error_tests).
-include_lib("eunit/include/eunit.hrl").

new_test() ->
    ?assertEqual(#{status => internal}, bg_error:new(internal)),
    ?assertEqual(#{status => internal, message => <<"日"/utf8>>}, bg_error:new(internal, "日")),
    ?assertThrow({grpc_error, #{status := not_found}}, bg_error:raise(not_found, "x")),
    ?assertEqual(#{status => aborted}, bg_error:from_exception(throw, {grpc_error, #{status => aborted}}, [])),
    %% 其余异常：unknown，不泄露细节
    ?assertEqual(#{status => unknown, message => <<"unexpected error in handler">>},
                 bg_error:from_exception(error, {badmatch, secret}, [])).

%% google.rpc.Status 详情往返（§9.3）
details_roundtrip_test() ->
    Ds = [bg_error:bad_request([{"name", "must not be empty"}]), bg_error:retry_info(1500),
          bg_error:error_info("QUOTA", "example.com", #{<<"k">> => <<"v">>})],
    E = bg_error:new(invalid_argument, "bad", Ds),
    T = bg_headers:trailers(E),
    ?assert(lists:keymember(<<"grpc-status-details-bin">>, 1, T)),
    {error, Got} = bg_error:from_trailers(T, 200),
    ?assertMatch(#{status := invalid_argument, message := <<"bad">>, details := Ds, status_details := _}, Got),
    [{ok, 'google.rpc.BadRequest', BR}, {ok, 'google.rpc.RetryInfo', RI}, {ok, 'google.rpc.ErrorInfo', EI}] =
        [bg_error:unpack(D) || D <- maps:get(details, Got)],
    ?assertMatch(#{field_violations := [#{field := <<"name">>, description := <<"must not be empty">>}]}, BR),
    ?assertEqual(#{retry_delay => #{seconds => 1, nanos => 500000000}}, RI),
    ?assertMatch(#{reason := <<"QUOTA">>, domain := <<"example.com">>, metadata := #{<<"k">> := <<"v">>}}, EI),
    %% 透传：收到的原始字节原样发出
    ?assertEqual(maps:get(status_details, Got), bg_error:status_details(Got)).

all_helpers_test() ->
    Ds = [bg_error:debug_info(["a", "b"], "d"), bg_error:quota_failure([{"s", "d"}]),
          bg_error:precondition_failure([{"T", "s", "d"}]), bg_error:request_info("id", "x"),
          bg_error:resource_info("t", "n", "o", "d"), bg_error:help([{"docs", "https://example.com"}]),
          bg_error:localized_message("zh-CN", "坏了")],
    Types = [T || D <- Ds, {ok, T, _} <- [bg_error:unpack(D)]],
    ?assertEqual(['google.rpc.DebugInfo', 'google.rpc.QuotaFailure', 'google.rpc.PreconditionFailure',
                  'google.rpc.RequestInfo', 'google.rpc.ResourceInfo', 'google.rpc.Help',
                  'google.rpc.LocalizedMessage'], Types),
    {ok, _, LM} = bg_error:unpack(lists:last(Ds)),
    ?assertEqual(#{locale => <<"zh-CN">>, message => <<"坏了"/utf8>>}, LM),
    ?assertEqual(error, bg_error:unpack(#{type_url => <<"type.googleapis.com/no.such.Type_xyz_123">>, value => <<>>})),
    ?assertEqual(error, bg_error:unpack(not_any)).

details_bin(Code) ->
    base64:encode(iolist_to_binary(google_rpc_status_pb:encode_msg(#{code => Code, message => <<"m">>},
                                                                    'google.rpc.Status'))).

%% 详情里的 code 必须与 grpc-status 一致，消费方 MUST 校验
code_mismatch_test() ->
    T = [{<<"grpc-status">>, <<"5">>}, {<<"grpc-status-details-bin">>, details_bin(3)}],
    ?assertMatch({error, #{status := internal, message := <<"grpc-status-details-bin code 3 contradicts grpc-status 5">>}},
                 bg_error:from_trailers(T, 200)),
    ?assertMatch({error, #{status := not_found}},
                 bg_error:from_trailers([{<<"grpc-status">>, <<"5">>}, {<<"grpc-status-details-bin">>, details_bin(5)}], 200)).

malformed_test() ->
    ?assertMatch({error, #{status := internal}},
                 bg_error:from_trailers([{<<"grpc-status">>, <<"5">>}, {<<"grpc-status-details-bin">>, <<"!!">>}], 200)),
    ?assertMatch({error, #{status := internal}},
                 bg_error:from_trailers([{<<"grpc-status">>, <<"5">>},
                                         {<<"grpc-status-details-bin">>, base64:encode(<<255, 255, 255>>)}], 200)),
    ?assertMatch({error, #{status := internal}}, bg_error:from_trailers([{<<"grpc-status">>, <<"x">>}], 200)),
    %% 没有 grpc-status
    ?assertMatch({error, #{status := unknown, message := <<"missing grpc-status">>}}, bg_error:from_trailers([], 200)),
    ?assertMatch({error, #{status := unknown}}, bg_error:from_trailers([], undefined)),
    ?assertMatch({error, #{status := unauthenticated}}, bg_error:from_trailers([], 401)).

ok_status_test() ->
    %% ok 不带详情；收到 ok + 详情时忽略详情
    ?assertEqual(undefined, bg_error:status_details(#{status => ok, details => [bg_error:retry_info(1)]})),
    ?assertEqual({ok, []}, bg_error:from_trailers([{<<"grpc-status">>, <<"0">>},
                                                   {<<"grpc-status-details-bin">>, details_bin(5)}], 200)),
    ?assertEqual(undefined, bg_error:status_details(#{status => internal})).
