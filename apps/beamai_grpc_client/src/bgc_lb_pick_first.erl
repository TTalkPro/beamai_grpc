-module(bgc_lb_pick_first).
-moduledoc """
pick_first（gRFC A62 的子集，`bgc_lb`）：

- 一轮按地址顺序一个一个试（同一时刻一个连接）；当前地址 `transient_failure` 就试下一个；
- 一轮都失败进"粘性 transient_failure"：对外一直报 `transient_failure`，各地址退避到期回 `idle`
  时立刻再连，谁先 `ready` 用谁；
- 选中的连接断了（回 `idle`）对外报 `idle`，下一次调用重新开始一轮；
- 地址表更新：选中的还在就保留，否则（正在连时）重新开始一轮；
- `shuffle => true`（service config 的 `shuffleAddressList`）：每次地址表更新时打乱顺序。
""".
-behaviour(bgc_lb).

-export([init/1, update/2, sub_state/4, exit_idle/2, state/2, ready/2]).

init(Cfg) ->
    #{shuffle => maps:get(shuffle, Cfg, false), order => [], selected => undefined,
      pass => undefined, sticky_tf => false}.

update(Subs, #{shuffle := Sh, selected := Sel} = St0) ->
    Pids = [P || {P, _} <- Subs],
    Order = case Sh of
                true -> [P || {_, P} <- lists:sort([{rand:uniform(), P} || P <- Pids])];
                false -> Pids
            end,
    St = St0#{order := Order},
    case lists:member(Sel, Pids) of
        true -> {[], St};
        false ->
            Active = maps:get(pass, St) =/= undefined orelse maps:get(sticky_tf, St),
            case Active of
                true -> start_pass(Subs, St#{selected := undefined, sticky_tf := false});
                false -> {[], St#{selected := undefined}}
            end
    end.

exit_idle(Subs, St) -> start_pass(Subs, St).

start_pass(_Subs, #{order := []} = St) ->
    {[], St#{pass := undefined, sticky_tf := true}};
start_pass(Subs, #{order := [P | _]} = St) ->
    case state_of(P, Subs) of
        ready -> {[], St#{selected := P, pass := undefined}};
        _ -> {[{connect, P}], St#{pass := 1, sticky_tf := false}}
    end.

sub_state(P, ready, Subs, #{selected := undefined} = St) ->
    Others = [{disconnect, Q} || {Q, S} <- Subs, Q =/= P, S =:= connecting orelse S =:= ready],
    {Others, St#{selected := P, pass := undefined, sticky_tf := false}};
sub_state(P, ready, _Subs, #{selected := Sel} = St) when P =/= Sel ->
    {[{disconnect, P}], St};
sub_state(P, transient_failure, _Subs, #{pass := N, order := Order} = St) when is_integer(N) ->
    case index(P, Order) of
        N when N < length(Order) -> {[{connect, lists:nth(N + 1, Order)}], St#{pass := N + 1}};
        N -> {[], St#{pass := undefined, sticky_tf := true}};
        _ -> {[], St}
    end;
sub_state(P, idle, Subs, #{selected := P} = St) ->
    _ = Subs,
    {[], St#{selected := undefined}};
sub_state(P, idle, _Subs, #{sticky_tf := true} = St) ->
    {[{connect, P}], St};
sub_state(_P, _S, _Subs, St) ->
    {[], St}.

state(Subs, #{selected := Sel, pass := Pass, sticky_tf := TF}) ->
    case Sel =/= undefined andalso state_of(Sel, Subs) =:= ready of
        true -> ready;
        false when TF -> transient_failure;
        false when Pass =/= undefined -> connecting;
        false -> idle
    end.

ready(Subs, #{selected := Sel}) ->
    [Sel || Sel =/= undefined, state_of(Sel, Subs) =:= ready].

state_of(P, Subs) ->
    case lists:keyfind(P, 1, Subs) of
        {_, S} -> S;
        false -> undefined
    end.

index(P, L) -> index(P, L, 1).
index(_, [], _) -> undefined;
index(P, [P | _], I) -> I;
index(P, [_ | T], I) -> index(P, T, I + 1).
