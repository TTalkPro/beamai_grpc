-module(bgc_orca).
-moduledoc """
ORCA 客户端（gRFC A51 / A58，designs/orca.md）。

- 应用：`load_report/1` 从调用结果的 trailers 里取服务端的负载报告；
- 负载均衡：报告的 utilization / qps / eps 记在 subchannel 的计数器里（下标 14～18，见下），
  `weight/3` 按 A58 的公式算权重。记录来自每个调用的 trailers（策略要 `per_call` 时由 `bgc_call` 记）或
  subchannel 的 OOB 流（策略要 `{oob, Ms}` 时由 `bgc_subchannel` 记）。

计数器下标：14 utilization、15 qps、16 eps（float 的 64 位位模式存进计数器：不丢精度、不溢出）、17 最近一次有效报告的时间、
18 non_empty_since（毫秒系统时间；0 表示没有）。subchannel 每次连上时把 18 清零。
""".

-export([load_report/1, record/2, weight/3, default_config/0]).

-define(U, 14).
-define(Q, 15).
-define(E, 16).
-define(LAST, 17).
-define(SINCE, 18).

%% float 与计数器里的 64 位有符号整数互转（位模式）
-define(F2I(F), (fun(X) -> <<I_:64/signed>> = <<X:64/float>>, I_ end)(F)).
-define(I2F(I), (fun(Y) -> <<F_:64/float>> = <<Y:64/signed>>, F_ end)(I)).

-doc "调用的 trailers（`bgc:trailers/1` 或 unary 结果里的 `trailers`）里的负载报告。".
-spec load_report([{binary(), binary()}]) -> {ok, map()} | none.
load_report(Trailers) -> bg_orca:from_trailers(Trailers).

-doc """
记一份报告（utilization 与 qps 都大于 0 才算有效，否则忽略，与 A58 一致；负的 eps 按 0）。
值来自后端，不可信：非有限值（proto 的 double 可以是 inf / nan）同样忽略。
""".
-spec record(counters:counters_ref(), map()) -> ok.
record(C, Report) ->
    case bg_orca:load(Report) of
        {U, Q, E0} when is_float(U), is_float(Q), is_float(E0), U > 0, Q > 0, U < 1.0e300, Q < 1.0e300 ->
            E = case E0 > 0 andalso E0 < 1.0e300 of true -> E0; false -> 0.0 end,
            Now = erlang:system_time(millisecond),
            counters:put(C, ?U, ?F2I(U)),
            counters:put(C, ?Q, ?F2I(Q)),
            counters:put(C, ?E, ?F2I(E)),
            counters:put(C, ?LAST, Now),
            _ = counters:get(C, ?SINCE) =:= 0 andalso counters:put(C, ?SINCE, Now) =:= ok,
            ok;
        _ ->
            ok
    end.

-doc "`weighted_round_robin` 的缺省配置（毫秒；gRFC A58）。".
-spec default_config() -> map().
default_config() ->
    #{enable_oob_load_report => false, oob_reporting_period => 10000, blackout_period => 10000,
      weight_expiration_period => 180000, weight_update_period => 1000, error_utilization_penalty => 1.0}.

-doc """
当前权重（gRFC A58 的 GetWeight）：超过 `weight_expiration_period` 没有报告时为 0 并重新开始 blackout；
在 `blackout_period` 里为 0；否则 `qps / (utilization + eps / qps * error_utilization_penalty)`。
""".
-spec weight(counters:counters_ref(), map(), integer()) -> float().
weight(C, Cfg, Now) ->
    case counters:get(C, ?LAST) of
        0 -> 0.0;
        Last ->
            case Now - Last >= maps:get(weight_expiration_period, Cfg) of
                true ->
                    counters:put(C, ?SINCE, 0),
                    0.0;
                false ->
                    Since = counters:get(C, ?SINCE),
                    Blackout = maps:get(blackout_period, Cfg),
                    case Blackout > 0 andalso (Since =:= 0 orelse Now - Since < Blackout) of
                        true -> 0.0;
                        false ->
                            U = ?I2F(counters:get(C, ?U)),
                            Q = ?I2F(counters:get(C, ?Q)),
                            E = ?I2F(counters:get(C, ?E)),
                            %% record/2 保证 U、Q > 0、E >= 0，分母不会是 0；结果仍可能溢出成 inf，按 0
                            try Q / (U + E / Q * maps:get(error_utilization_penalty, Cfg)) of
                                W when W > 0, W < 1.0e300 -> W;
                                _ -> 0.0
                            catch error:badarith -> 0.0
                            end
                    end
            end
    end.
