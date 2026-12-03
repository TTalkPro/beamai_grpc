-module(route_guide).
-moduledoc """
route_guide 示例的客户端：起服务端，用生成的 `routeguide_route_guide_client` 依次做四种调用。

    rebar3 shell
    1> route_guide:demo().
""".

-export([demo/0]).

-define(C, routeguide_route_guide_client).

-spec demo() -> map().
demo() ->
    {ok, _} = application:ensure_all_started([beamai_grpc_server, beamai_grpc_client]),
    {ok, Port} = rg_server:start(0),
    {ok, _} = beamai_grpc_client:start_channel(rg, {"localhost", Port}, #{}),
    try
        [#{location := Known} | _] = rg_server:features(),
        %% unary
        {ok, #{name := Name}, _} = ?C:get_feature(rg, Known, #{timeout => 5000}),
        %% server streaming
        Rect = #{lo => #{latitude => 400000000, longitude => -750000000},
                 hi => #{latitude => 420000000, longitude => -730000000}},
        {ok, S1} = ?C:list_features(rg, Rect, #{timeout => 5000}),
        {ok, Features, _} = bgc:recv_all(S1, 5000),
        %% client streaming
        {ok, S2} = ?C:record_route(rg, #{timeout => 5000}),
        [ok = bgc:send(S2, L) || #{location := L} <- rg_server:features()],
        ok = bgc:close_send(S2),
        {ok, [Summary], _} = bgc:recv_all(S2, 5000),
        %% bidi
        {ok, S3} = ?C:route_chat(rg, #{timeout => 5000}),
        Notes = [#{location => Known, message => M} || M <- [<<"first">>, <<"second">>, <<"third">>]],
        [ok = bgc:send(S3, N) || N <- Notes],
        ok = bgc:close_send(S3),
        {ok, Echoed, _} = bgc:recv_all(S3, 5000),
        #{get_feature => Name,
          list_features => length(Features),
          record_route => Summary,
          route_chat => [M || #{message := M} <- Echoed]}
    after
        beamai_grpc_client:stop_channel(rg),
        rg_server:stop()
    end.
