-module(bgs_orca_service).
-moduledoc """
`xds.service.orca.v3.OpenRcaService`（gRFC A51 的 OOB 报告，designs/orca.md）：服务端选项
`orca => #{recorder => Name, oob => true}` 时注册。

`StreamCoreMetrics`：收到请求先发一次，之后每个间隔发一次 `bgs_orca:report(Name)` 的当前值（不管变没变）。
间隔 = max(请求里的 `report_interval`, `min_report_interval`)，请求没给（0）时取 `min_report_interval`
（缺省 30 s）。客户端断开时 handler 被取消，流随之结束。
""".

-export([stream_core_metrics/2]).

-define(MIN_INTERVAL, 30000).

-doc false.
stream_core_metrics(Req, Stream) ->
    Orca = orca_config(bgs_ctx:server(bgs_stream_ref:ctx(Stream))),
    Min = maps:get(min_report_interval, Orca, ?MIN_INTERVAL),
    Asked = case maps:get(report_interval, Req, undefined) of
                #{} = D -> maps:get(seconds, D, 0) * 1000 + maps:get(nanos, D, 0) div 1000000;
                _ -> 0
            end,
    loop(Stream, maps:get(recorder, Orca), max(Asked, Min)).

loop(Stream, Recorder, Interval) ->
    case bgs_stream_ref:send(Stream, bgs_orca:report(Recorder)) of
        ok ->
            timer:sleep(Interval),
            loop(Stream, Recorder, Interval);
        {error, cancelled} -> exit({shutdown, cancelled});
        {error, _} = E -> E
    end.

%% 取自这个 server 监听的协议选项（随监听起停）
orca_config(Server) ->
    try ranch:get_protocol_options({beamai_grpc_server, Server}) of
        #{beamai_grpc_server := #{orca := #{} = O}} -> O;
        _ -> #{}
    catch _:_ -> #{}
    end.
