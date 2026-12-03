-module(beamai_grpc_tests).
-include_lib("eunit/include/eunit.hrl").

%% PROTOCOL-HTTP2.md 推荐的 user-agent 结构："grpc-" Language ?("-" Variant) "/" Version
user_agent_test() ->
    UA = beamai_grpc:user_agent(),
    ?assertMatch({match, _}, re:run(UA, "^grpc-erlang-beamai/[0-9]+\\.[0-9]+\\.[0-9]+ \\(OTP [0-9]+\\)$")),
    ?assertEqual("0.1.0", beamai_grpc:version()).
