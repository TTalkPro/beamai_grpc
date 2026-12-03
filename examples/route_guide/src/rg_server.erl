-module(rg_server).
-moduledoc """
route_guide 服务端：实现生成的 `routeguide_route_guide_bhvr`，四种调用方式各一个。
地点数据是写死的几条（grpc 官方示例用一个 json 文件）。
""".
-behaviour(routeguide_route_guide_bhvr).

-export([start/1, stop/0, features/0]).
-export([get_feature/2, list_features/2, record_route/1, route_chat/1]).

-spec start(inet:port_number()) -> {ok, inet:port_number()}.
start(Port) ->
    {ok, _} = beamai_grpc_server:start(route_guide, #{port => Port, services => [?MODULE],
                                                     health => true, reflection => true}),
    {ok, beamai_grpc_server:port(route_guide)}.

stop() -> beamai_grpc_server:stop(route_guide).

features() ->
    [#{name => N, location => #{latitude => La, longitude => Lo}}
     || {N, La, Lo} <- [{<<"Berkshire Valley Management Area Trail, Jefferson, NJ, USA">>, 409146138, -746188906},
                        {<<"101 New Jersey 10, Whippany, NJ 07981, USA">>, 408122808, -743999179},
                        {<<"U.S. 6, Shohola, PA 18458, USA">>, 413628156, -749015468},
                        {<<"5 Conners Road, Kingston, NY 12401, USA">>, 419999544, -740371136}]].

%% unary：坐标上有地点就返回它，没有就返回名字为空的 Feature
get_feature(Point, Ctx) ->
    case [F || #{location := L} = F <- features(), L =:= Point] of
        [F | _] -> {ok, F, Ctx};
        [] -> {ok, #{location => Point}, Ctx}
    end.

%% server streaming：矩形里的地点逐个发出
list_features(#{lo := Lo, hi := Hi}, Stream) ->
    [ok = bgs_stream_ref:send(Stream, F) || #{location := L} = F <- features(), inside(L, Lo, Hi)],
    ok.

%% client streaming：收完一串坐标后汇总
record_route(Stream) ->
    T0 = erlang:monotonic_time(second),
    record(Stream, undefined, #{point_count => 0, feature_count => 0, distance => 0}, T0).

record(Stream, Prev, Acc, T0) ->
    case bgs_stream_ref:recv(Stream) of
        {ok, P, Stream1} ->
            #{point_count := N, feature_count := FC, distance := D} = Acc,
            Hit = case get_feature(P, ctx) of {ok, #{name := _}, _} -> 1; _ -> 0 end,
            D1 = case Prev of undefined -> D; _ -> D + distance(Prev, P) end,
            record(Stream1, P, Acc#{point_count := N + 1, feature_count := FC + Hit, distance := D1}, T0);
        eos ->
            {ok, Acc#{elapsed_time => erlang:monotonic_time(second) - T0}, Stream};
        {error, _} = E -> E
    end.

%% bidi：每收到一条笔记，先回之前在同一坐标上的全部笔记，再记下这条
route_chat(Stream) -> chat(Stream, #{}).

chat(Stream, Notes) ->
    case bgs_stream_ref:recv(Stream) of
        {ok, #{location := L} = Note, Stream1} ->
            Prev = maps:get(L, Notes, []),
            [ok = bgs_stream_ref:send(Stream1, N) || N <- lists:reverse(Prev)],
            chat(Stream1, Notes#{L => [Note | Prev]});
        eos -> ok;
        {error, _} = E -> E
    end.

inside(#{latitude := La, longitude := Lo}, #{latitude := La1, longitude := Lo1}, #{latitude := La2, longitude := Lo2}) ->
    La >= min(La1, La2) andalso La =< max(La1, La2) andalso Lo >= min(Lo1, Lo2) andalso Lo =< max(Lo1, Lo2).

%% 两点间的大圆距离（米），与 grpc 示例的算法相同
distance(#{latitude := La1, longitude := Lo1}, #{latitude := La2, longitude := Lo2}) ->
    R = 6371000, F = 1.0e7,
    P1 = math:pi() * La1 / F / 180, P2 = math:pi() * La2 / F / 180,
    DP = P2 - P1, DL = math:pi() * (Lo2 - Lo1) / F / 180,
    A = math:pow(math:sin(DP / 2), 2) + math:cos(P1) * math:cos(P2) * math:pow(math:sin(DL / 2), 2),
    round(R * 2 * math:atan2(math:sqrt(A), math:sqrt(1 - A))).
