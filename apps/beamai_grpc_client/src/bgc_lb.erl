-module(bgc_lb).
-moduledoc """
负载均衡策略 behaviour（designs/grpc-client.md §3）。channel 管 subchannel 的增删（每个地址一个）
和状态跟踪，策略只决定连哪些、断哪些、对外报什么状态、哪些 subchannel 可以选。

`Subs` 是按地址顺序的 `[{Pid, State}]`，State 是 `bgc_subchannel:state()`。回调返回的动作：
`{connect, Pid}`、`{disconnect, Pid}`。

- `init(Config)`：Config 来自 service config 或 channel 选项（pick_first 的 `shuffle`）；
- `update(Subs, St)`：地址表变了（channel 已增删 subchannel）；
- `sub_state(Pid, State, Subs, St)`：某个 subchannel 状态变了（Subs 已是新状态）；
- `exit_idle(Subs, St)`：channel 处于 idle 时来了调用；
- `state(Subs, St)`：对外的 channel 状态；
- `ready(Subs, St)`：可以选的 subchannel（选择器在这些里面轮询）。

内置 `bgc_lb_pick_first`（缺省，gRFC A62）与 `bgc_lb_round_robin`。
""".

-export([module/1]).

-type subs() :: [{pid(), bgc_subchannel:state()}].
-type action() :: {connect, pid()} | {disconnect, pid()}.
-export_type([subs/0, action/0]).

-callback init(map()) -> term().
-callback update(subs(), St) -> {[action()], St}.
-callback sub_state(pid(), bgc_subchannel:state(), subs(), St) -> {[action()], St}.
-callback exit_idle(subs(), St) -> {[action()], St}.
-callback state(subs(), term()) -> idle | connecting | ready | transient_failure.
-callback ready(subs(), term()) -> [pid()].

-doc "策略名 → 模块。".
-spec module(pick_first | round_robin | module()) -> module().
module(pick_first) -> bgc_lb_pick_first;
module(round_robin) -> bgc_lb_round_robin;
module(M) when is_atom(M) -> M.
