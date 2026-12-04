# ORCA 负载报告与 weighted_round_robin（gRFC A51、A58）

后端把自己的负载（CPU、qps、错误率、自定义指标）用 `xds.data.orca.v3.OrcaLoadReport` 报给客户端；客户端的
`weighted_round_robin` 策略据此按权重分配调用。

## 1. 服务端（A51）

```erlang
beamai_grpc_server:start(api, #{..., orca => #{recorder => api_load}}),
bgs_orca:set(api_load, cpu_utilization, 0.42),          % 任何进程，随时
%% handler 里：
bgs_orca:record_request_cost(<<"db">>, 3).
```

- 选项 `orca => #{recorder => Name, per_call => boolean(), oob => boolean(), min_report_interval => Ms}`：
  - 每个调用的报告（`per_call`，缺省 true）：调用结束（成功或失败）时把「按服务端记录的值（给了
    `recorder` 时）+ 按调用记录的值（同名以按调用的为准，map 按键合并）」编码进 trailer
    `endpoint-load-metrics-bin`；两者都为空时不发。在 `bgs_handler` 交出结束命令时加；
  - OOB（`oob => true`，要给 `recorder`）：注册 `xds.service.orca.v3.OpenRcaService`（`bgs_orca_service`）。
    `StreamCoreMetrics` 收到请求先发一次，之后每 max(请求的 `report_interval`, `min_report_interval`) 发一次
    当前值（不管变没变，与 A51 一致）；`min_report_interval` 缺省 30 s，请求没给间隔时取它。
- 按服务端记录（`bgs_orca:set/3`、`delete/2`、`put_utilization/3`、`delete_utilization/2`、
  `set_all_utilization/2`、`clear/1`、`report/1`）：按名字区分，存在 `beamai_grpc_server` 监督树下的
  public ETS 表里，写不经过进程。`set_all_utilization` 不是原子的（A51 允许）。
- 按调用记录（`bgs_orca:record/2`、`record_utilization/2`、`record_request_cost/2`、`record_named/2`）：
  handler 进程的进程字典，只对当前调用有效。
- `qps` 对应 proto 的 `rps_fractional`（旧字段 `rps` 不用）。

## 2. 客户端

- 应用：`bgc_orca:load_report(Trailers)` 从调用结果的 trailers 取报告（`{ok, Map} | none`）。
- 负载均衡：策略的可选回调 `orca/1` 返回 `per_call` 或 `{oob, Ms}`（`bgc_lb`）：
  - `per_call`：channel 把它放进选择器（`persistent_term`）；`bgc_call` 在每次尝试收到 trailers
    （或 Trailers-Only）时把报告记进这次尝试所用 subchannel 的计数器（`bgc_orca:record/2`）。没有报告时什么都不做。
  - `{oob, Ms}`：channel 调 `bgc_subchannel:oob/2`；subchannel 连上后在这个连接上开
    `OpenRcaService/StreamCoreMetrics`（gun 的回复发给 subchannel 自己），收到的报告记进计数器。UNIMPLEMENTED 时
    这个连接上不再开（记 channelz trace、写 error 日志）；其他结束按退避重开，收到报告后退避清零；连接断开 /
    GOAWAY 时随连接结束；间隔变了就取消重开。
- 报告只记 A58 用到的量：utilization（`application_utilization`，为 0 时 `cpu_utilization`）、qps、eps，
  以及两个时间（最近一次有效报告、`non_empty_since`），都在 subchannel 的 `counters` 里（下标 14～18；
  三个量存 float 的 64 位位模式，不丢精度、不溢出），调用方直接写，不经过任何进程。
- 值来自后端，不可信：utilization 或 qps 不是正的有限值的报告忽略，负的 eps 按 0，算出的权重不是正的有限值按 0。
  五个下标逐个写，并发的两份报告可能各取一半（只影响一次权重，下一份报告就纠正）。

## 3. weighted_round_robin（A58）

- 配置：service config `{"weighted_round_robin": {...}}`（`enableOobLoadReport`、`oobReportingPeriod` 10 s、
  `blackoutPeriod` 10 s、`weightExpirationPeriod` 3 min、`weightUpdatePeriod` 1 s（不小于 100 ms）、
  `errorUtilizationPenalty` 1.0（负数不合法））；channel 选项 `lb_policy => weighted_round_robin` 用缺省值。
- 连接管理、对外状态同 `round_robin`。
- 权重：`qps / (utilization + eps / qps * errorUtilizationPenalty)`；超过 `weightExpirationPeriod` 没有有效报告
  为 0 并重新开始 blackout；第一次有效报告（或重新连上）后 `blackoutPeriod` 内为 0。
- 选择器：channel 每 `weightUpdatePeriod` 重算（策略的可选回调 `update_period/1`、`weights/2`）。权重为 0 的按非零
  权重的平均值；非零的不到两个时退化为普通轮询。按权重用 EDF 生成一张调度表（每个下标在一轮里出现的次数与权重成正比，
  最大权重缩放到 100，最小 1；初始 deadline 随机，避免成片），放进选择器；调用方用原子计数在表里轮转——
  与原来的轮询一样不经过 channel 进程。
- 不实现：xDS 的 `ClientSideWeightedRoundRobin`（不做 xDS）。

## 4. 测试

- `bgc_orca_tests`：报告编解码、权重公式与错误率惩罚、blackout / 过期、调度表的比例与交错、service config、策略回调。
- `bgs_orca_tests`：按服务端记录的增删改、两种记录的合并、trailer。
- `bgc_SUITE` 的 `orca` 组：trailer 里的报告（成功、失败、没开 orca）、OOB 服务按间隔推送、
  两个后端负载 10:1 时 per-call 与 OOB 两种方式的实际分配（实测 500:50）、后端没有 OOB 服务时退化为轮询并记 trace。
