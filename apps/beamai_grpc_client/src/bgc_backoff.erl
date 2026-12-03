-module(bgc_backoff).
-moduledoc """
连接退避（connection-backoff.md）：初始 1 s，倍数 1.6，抖动 ±20%，上限 120 s；每次尝试的连接超时
取 `max(本轮截止时间, now + MIN_CONNECT_TIMEOUT = 20 s)`。

纯数据，随机数可注入（`rand => fun(() -> float())`，返回 [0, 1)），测试不依赖真实时钟。
""".
-export([new/1, attempt/2, reset/1]).
-export_type([t/0]).

-opaque t() :: #{initial := pos_integer(), multiplier := float(), jitter := float(), max := pos_integer(),
                 min_connect := pos_integer(), rand := fun(() -> float()), current := undefined | number()}.

-doc "选项：`initial`、`multiplier`、`jitter`、`max`、`min_connect_timeout`（毫秒），`rand`。".
-spec new(map()) -> t().
new(Opts) ->
    #{initial => maps:get(initial, Opts, 1000),
      multiplier => float(maps:get(multiplier, Opts, 1.6)),
      jitter => float(maps:get(jitter, Opts, 0.2)),
      max => maps:get(max, Opts, 120000),
      min_connect => maps:get(min_connect_timeout, Opts, 20000),
      rand => maps:get(rand, Opts, fun rand:uniform_real/0),
      current => undefined}.

-doc """
开始一次连接尝试（Now 为单调毫秒）。返回 `{ConnectTimeout, Deadline, B}`：连接最多等
ConnectTimeout 毫秒；失败后要等到 Deadline 才能再试。第一次不加抖动（与规范的伪代码一致）。
""".
-spec attempt(integer(), t()) -> {pos_integer(), integer(), t()}.
attempt(Now, #{initial := I, current := undefined, min_connect := Min} = B) ->
    {max(I, Min), Now + I, B#{current := I}};
attempt(Now, #{current := C, multiplier := M, max := Max, jitter := J, rand := R, min_connect := Min} = B) ->
    Cur = min(C * M, Max),
    Delay = round(Cur + (R() * 2 - 1) * J * Cur),
    {max(Delay, Min), Now + Delay, B#{current := Cur}}.

-doc "连上之后重置。".
-spec reset(t()) -> t().
reset(B) -> B#{current := undefined}.
