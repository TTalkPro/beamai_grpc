-module(bgc_lb_round_robin).
-moduledoc """
round_robin（`bgc_lb`）：每个地址一个连接，全部连上；在 `ready` 的之间轮询（选择器里的
`atomics` 计数器）。断开回 `idle` 的立刻重连（退避只在连接失败后生效）。对外状态：任一 ready 即
ready；否则有在连的即 connecting；全部 transient_failure 即 transient_failure。
""".
-behaviour(bgc_lb).

-export([init/1, update/2, sub_state/4, exit_idle/2, state/2, ready/2]).

init(_Cfg) -> #{active => false}.

update(Subs, #{active := true} = St) -> {connect_idle(Subs), St};
update(_Subs, St) -> {[], St}.

exit_idle(Subs, St) -> {connect_idle(Subs), St#{active := true}}.

sub_state(P, idle, _Subs, #{active := true} = St) -> {[{connect, P}], St};
sub_state(_P, _S, _Subs, St) -> {[], St}.

state(_Subs, #{active := false}) -> idle;
state([], _) -> transient_failure;
state(Subs, _) ->
    Ss = [S || {_, S} <- Subs],
    case lists:member(ready, Ss) of
        true -> ready;
        false ->
            case lists:all(fun(S) -> S =:= transient_failure end, Ss) of
                true -> transient_failure;
                false -> connecting
            end
    end.

ready(Subs, _St) -> [P || {P, ready} <- Subs].

connect_idle(Subs) -> [{connect, P} || {P, idle} <- Subs].
