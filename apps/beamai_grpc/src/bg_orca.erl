-module(bg_orca).
-moduledoc """
ORCA 负载报告（gRFC A51，designs/orca.md）的公共部分：`xds.data.orca.v3.OrcaLoadReport` 的编解码、
trailer 键、权重用到的几个量。

报告用 map 表示，字段名与 proto 相同：

```erlang
#{cpu_utilization => float(), mem_utilization => float(), application_utilization => float(),
  rps_fractional => float(),          % qps
  eps => float(),
  utilization => #{binary() => float()}, request_cost => #{binary() => float()},
  named_metrics => #{binary() => float()}}
```
""".

-export([trailer_key/0, encode/1, decode/1, from_trailers/1, load/1]).

-define(PB, xds_data_orca_v3_orca_load_report_pb).
-define(MSG, 'xds.data.orca.v3.OrcaLoadReport').

-doc "每个调用的报告放在这个 trailer 里（`-bin`，值是编码后的 `OrcaLoadReport`）。".
-spec trailer_key() -> binary().
trailer_key() -> <<"endpoint-load-metrics-bin">>.

-spec encode(map()) -> binary().
encode(Report) -> iolist_to_binary(?PB:encode_msg(Report, ?MSG)).

-spec decode(binary()) -> {ok, map()} | error.
decode(Bin) ->
    try {ok, ?PB:decode_msg(Bin, ?MSG)}
    catch _:_ -> error
    end.

-doc "从 trailers（或 Trailers-Only 的响应头）里取出报告；没有或解不开时 `none`。".
-spec from_trailers([{binary(), binary()}]) -> {ok, map()} | none.
from_trailers(Md) ->
    case lists:keyfind(trailer_key(), 1, Md) of
        {_, Bin} ->
            case decode(Bin) of
                {ok, R} -> {ok, R};
                error -> none
            end;
        false -> none
    end.

-doc """
权重用到的量（gRFC A58）：`{Utilization, Qps, Eps}`。Utilization 优先取 `application_utilization`，
为 0 时取 `cpu_utilization`。
""".
-spec load(map()) -> {float(), float(), float()}.
load(R) ->
    U = case num(maps:get(application_utilization, R, 0.0)) of
            A when A > 0 -> A;
            _ -> num(maps:get(cpu_utilization, R, 0.0))
        end,
    {U, num(maps:get(rps_fractional, R, 0.0)), num(maps:get(eps, R, 0.0))}.

num(V) when is_number(V) -> float(V);
num(_) -> 0.0.   % nan / infinity
