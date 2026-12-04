-module(bgc_lb_weighted_round_robin).
-moduledoc """
weighted_round_robin（gRFC A58，designs/orca.md）：连接管理与对外状态同 `bgc_lb_round_robin`；选择时按
后端用 ORCA 报告的负载算出的权重分配（`bgc_orca:weight/3`）。

- 配置（service config 的 `{"weighted_round_robin": {...}}`，或 channel 选项 `lb_policy => weighted_round_robin`
  用缺省值）：`enableOobLoadReport`（缺省 false：用每个调用 trailers 里的报告）、`oobReportingPeriod`（10 s）、
  `blackoutPeriod`（10 s）、`weightExpirationPeriod`（3 min）、`weightUpdatePeriod`（1 s，不小于 100 ms）、
  `errorUtilizationPenalty`（1.0，不能为负）；
- 可选回调（`bgc_lb`）：`orca/1` 告诉 channel 要哪种报告，`weights/2` 给 ready 的 subchannel 算权重，
  `update_period/1` 是 channel 重算选择器的周期；
- 权重为 0（还没有报告、在 blackout 里或已过期）的按其余非零权重的平均值算；非零的不到两个时退化为普通轮询。
""".
-behaviour(bgc_lb).

-export([init/1, update/2, sub_state/4, exit_idle/2, state/2, ready/2]).
-export([orca/1, weights/2, update_period/1]).

-define(RR, bgc_lb_round_robin).

init(Cfg) ->
    #{rr => ?RR:init(#{}), cfg => maps:merge(bgc_orca:default_config(), maps:without([shuffle], Cfg))}.

update(Subs, #{rr := R} = St) -> wrap(?RR:update(Subs, R), St).
sub_state(P, S, Subs, #{rr := R} = St) -> wrap(?RR:sub_state(P, S, Subs, R), St).
exit_idle(Subs, #{rr := R} = St) -> wrap(?RR:exit_idle(Subs, R), St).
state(Subs, #{rr := R}) -> ?RR:state(Subs, R).
ready(Subs, #{rr := R}) -> ?RR:ready(Subs, R).

wrap({Actions, R}, St) -> {Actions, St#{rr := R}}.

-doc "要哪种负载报告：每个调用的 trailers，或每个 subchannel 一条 OOB 流（间隔毫秒）。".
-spec orca(map()) -> per_call | {oob, pos_integer()}.
orca(#{cfg := #{enable_oob_load_report := true, oob_reporting_period := P}}) -> {oob, P};
orca(_) -> per_call.

-doc "ready 的 subchannel（`{Pid, Counter}`，按选择器里的顺序）的权重。".
-spec weights([{pid(), counters:counters_ref()}], map()) -> [float()].
weights(Entries, #{cfg := Cfg}) ->
    Now = erlang:system_time(millisecond),
    [bgc_orca:weight(C, Cfg, Now) || {_, C} <- Entries].

-spec update_period(map()) -> pos_integer().
update_period(#{cfg := #{weight_update_period := P}}) -> max(P, 100).
