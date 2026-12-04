-module(bgs_orca).
-moduledoc """
ORCA 服务端（gRFC A51，designs/orca.md）：两种记录方式。

**按服务端记录**（per-server recorder）：按名字区分，任何进程都可以改，值一直保留到删掉为止；
OOB 服务（`bgs_orca_service`）发的就是它，每个调用的报告也可以带上它：

```erlang
bgs_orca:set(my_rec, cpu_utilization, 0.42),
bgs_orca:put_utilization(my_rec, <<"queue">>, 0.3),
bgs_orca:report(my_rec).   %% => #{cpu_utilization => 0.42, utilization => #{<<"queue">> => 0.3}}
```

Field：`cpu_utilization`、`mem_utilization`、`application_utilization`、`qps`、`eps`（qps 对应
proto 的 `rps_fractional`）。

**按调用记录**（per-request recorder）：在 handler 进程里调用（`record/2`、`record_utilization/2`、
`record_request_cost/2`、`record_named/2`），只对当前调用有效；同一个量记多次以最后一次为准。

服务端选项 `orca => #{recorder => Name, per_call => boolean(), oob => boolean(), min_report_interval => Ms}`
打开后（`per_call` 缺省 true），调用结束时
把「按服务端记录的值（给了 `recorder` 时）+ 按调用记录的值（同名的以按调用的为准）」编码进 trailer
`endpoint-load-metrics-bin`；两者都为空时不发。`oob => true` 时注册 `xds.service.orca.v3.OpenRcaService`
（要给 `recorder`）。只要 OOB 时写 `per_call => false`。
""".
-behaviour(gen_server).

-export([set/3, delete/2, put_utilization/3, delete_utilization/2, set_all_utilization/2, report/1, clear/1]).
-export([record/2, record_utilization/2, record_request_cost/2, record_named/2]).
-export([call_report/1, add_trailer/2]).
-export([start_link/0, init/1, handle_call/3, handle_cast/2]).

-type field() :: cpu_utilization | mem_utilization | application_utilization | qps | eps.
-export_type([field/0]).

-define(TAB, bgs_orca).
-define(CALL, bgs_orca_call).

%%====================================================================
%% 按服务端记录

-spec set(term(), field(), number()) -> ok.
set(Name, Field, V) when is_number(V) ->
    true = ets:insert(?TAB, {{Name, field(Field)}, float(V)}),
    ok.

-spec delete(term(), field()) -> ok.
delete(Name, Field) ->
    true = ets:delete(?TAB, {Name, field(Field)}),
    ok.

-spec put_utilization(term(), unicode:chardata(), number()) -> ok.
put_utilization(Name, Key, V) when is_number(V) ->
    true = ets:insert(?TAB, {{Name, utilization, key(Key)}, float(V)}),
    ok.

-spec delete_utilization(term(), unicode:chardata()) -> ok.
delete_utilization(Name, Key) ->
    true = ets:delete(?TAB, {Name, utilization, key(Key)}),
    ok.

-doc "整体替换 utilization 表（不是原子的：并发读可能看到一半）。".
-spec set_all_utilization(term(), #{unicode:chardata() => number()}) -> ok.
set_all_utilization(Name, Map) ->
    true = ets:match_delete(?TAB, {{Name, utilization, '_'}, '_'}),
    maps:foreach(fun(K, V) -> put_utilization(Name, K, V) end, Map).

-doc "删掉这个名字下的全部值。".
-spec clear(term()) -> ok.
clear(Name) ->
    true = ets:match_delete(?TAB, {{Name, '_'}, '_'}),
    true = ets:match_delete(?TAB, {{Name, utilization, '_'}, '_'}),
    ok.

-doc "当前值组成的 `OrcaLoadReport` map（没有任何值时是 `#{}`）。".
-spec report(term()) -> map().
report(Name) ->
    Fields = maps:from_list([{F, V} || [F, V] <- ets:match(?TAB, {{Name, '$1'}, '$2'})]),
    case maps:from_list([{K, V} || [K, V] <- ets:match(?TAB, {{Name, utilization, '$1'}, '$2'})]) of
        U when map_size(U) =:= 0 -> Fields;
        U -> Fields#{utilization => U}
    end.

%% qps 在 proto 里叫 rps_fractional
field(qps) -> rps_fractional;
field(F) when F =:= cpu_utilization; F =:= mem_utilization; F =:= application_utilization; F =:= eps -> F;
field(F) -> erlang:error({bad_orca_field, F}).

key(K) -> unicode:characters_to_binary(K).

%%====================================================================
%% 按调用记录（handler 进程里）

-spec record(field(), number()) -> ok.
record(Field, V) when is_number(V) ->
    put(?CALL, (call())#{field(Field) => float(V)}),
    ok.

-spec record_utilization(unicode:chardata(), number()) -> ok.
record_utilization(K, V) -> record_map(utilization, K, V).

-spec record_request_cost(unicode:chardata(), number()) -> ok.
record_request_cost(K, V) -> record_map(request_cost, K, V).

-spec record_named(unicode:chardata(), number()) -> ok.
record_named(K, V) -> record_map(named_metrics, K, V).

record_map(Map, K, V) when is_number(V) ->
    C = call(),
    put(?CALL, C#{Map => (maps:get(Map, C, #{}))#{key(K) => float(V)}}),
    ok.

call() ->
    case get(?CALL) of
        undefined -> #{};
        M -> M
    end.

-doc "当前调用要发的报告：按服务端记录的值（Recorder 不是 `undefined` 时）合并按调用记录的值。".
-spec call_report(term()) -> map().
call_report(Recorder) ->
    Base = case Recorder of
               undefined -> #{};
               _ -> report(Recorder)
           end,
    maps:fold(fun(K, V, Acc) when is_map(V) -> Acc#{K => maps:merge(maps:get(K, Acc, #{}), V)};
                 (K, V, Acc) -> Acc#{K => V}
              end, Base, call()).

-doc false.
%% bgs_handler 在交出结束命令前调用：服务端开了 orca 时把报告加进 trailers
add_trailer(undefined, E) -> E;
add_trailer(#{per_call := false}, E) -> E;
add_trailer(#{} = Orca, E) ->
    case call_report(maps:get(recorder, Orca, undefined)) of
        R when map_size(R) =:= 0 -> E;
        R -> E#{trailers => maps:get(trailers, E, []) ++ [{bg_orca:trailer_key(), bg_orca:encode(R)}]}
    end.

%%====================================================================
%% 表的拥有者（beamai_grpc_server_sup 下）

-doc false.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc false.
init([]) ->
    _ = ets:new(?TAB, [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}]),
    {ok, #{}}.

-doc false.
handle_call(_Req, _From, S) -> {reply, ok, S}.

-doc false.
handle_cast(_Msg, S) -> {noreply, S}.
