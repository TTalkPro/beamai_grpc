-module(bg_channelz).
-moduledoc """
channelz 的实体登记（gRFC A14，designs/channelz.md）。服务端、server 连接、监听、channel、subchannel、
client 连接各自在起来时 `register/5`，登记的进程退出时自动注销。查询（`bgs_channelz` 服务）时调用登记时
给的数据函数取当前数据，所以登记表里只存引用，不存会变的值。

- 每个实体一个 id（正整数，节点内唯一、递增，所有种类共用）；没有起 `beamai_grpc` 应用时 `register/5`
  返回 `0`，其余函数对 `0` 什么都不做。
- trace：每个实体最多留最近 `?MAX_EVENTS` 条事件（`trace/3,4`），`num_events_logged` 是总数。
- 调用计数用 `counters`（`call_counters/0`）：1 started、2 succeeded、3 failed、4 最近一次开始的时间
  （系统时间纳秒）。`call_started/1`、`call_ended/2` 在调用方进程里直接改，不经过登记进程。
""".
-behaviour(gen_server).

-export([start_link/0, register/5, unregister/1, trace/3, trace/4, lookup/1, list/4, children/2,
         find/2]).
-export([call_counters/0, call_started/1, call_ended/2, call_data/1,
         now_ns/0, timestamp/1, address/1, state/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-export_type([kind/0, id/0, entry/0]).

-type kind() :: server | listen_socket | server_socket | channel | subchannel | socket.
-type id() :: non_neg_integer().
-type entry() :: #{id := id(), kind := kind(), parent := id(), name := binary(), pid := pid(),
                   data := fun(() -> map()), created := integer()}.

-define(TAB, bg_channelz).
-define(MAX_EVENTS, 32).

-spec start_link() -> gen_server:start_ret().
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc """
登记一个实体：Kind、父实体 id（没有写 0）、名字、数据函数（查询时在查询方进程里调用，返回该种类的
`*Data` / `Socket` 字段 map）、拥有者进程（退出即注销）。返回 id；登记进程没起时返回 0。
""".
-spec register(kind(), id(), unicode:chardata(), fun(() -> map()), pid()) -> id().
register(Kind, Parent, Name, Data, Owner) ->
    case whereis(?MODULE) of
        undefined -> 0;
        _ ->
            is_pid(Owner) orelse erlang:error({badarg, Owner}),
            try gen_server:call(?MODULE, {register, Kind, Parent, unicode:characters_to_binary(Name), Data, Owner})
            catch exit:_ -> 0
            end
    end.

-spec unregister(id()) -> ok.
unregister(0) -> ok;
unregister(Id) -> gen_server:cast(?MODULE, {unregister, Id}).

-doc "记一条 trace 事件（异步）。".
-spec trace(id(), info | warning | error, unicode:chardata()) -> ok.
trace(Id, Severity, Desc) -> trace(Id, Severity, Desc, undefined).

-doc "同 `trace/3`，带子实体（`{channel | subchannel, Id}`）。".
-spec trace(id(), info | warning | error, unicode:chardata(), {channel | subchannel, id()} | undefined) -> ok.
trace(0, _Severity, _Desc, _Child) -> ok;
trace(Id, Severity, Desc, Child) ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid, {trace, Id, Severity, unicode:characters_to_binary(Desc), Child, now_ns()})
    end.

-spec lookup(id()) -> {ok, entry(), map()} | error.
lookup(Id) ->
    try ets:lookup(?TAB, Id) of
        [{Id, E}] -> {ok, E, trace_of(Id, E)};
        [] -> error
    catch error:badarg -> error
    end.

-doc "按 id 升序列出某种实体里 id ≥ Start 的最多 Max 个（Max ≤ 0 时取 100）；返回是否已到末尾。".
-spec list(kind(), id() | any, id(), integer()) -> {[entry()], boolean()}.
list(Kind, Parent, Start, Max0) ->
    Max = case Max0 of
              N when N > 0 -> N;
              _ -> 100
          end,
    %% 按 id 排（直接排 map 会先比 created 等键，分页时会漏 / 重）
    All = [E || {_, E} <- lists:keysort(1, [{Id, E} || {Id, #{kind := K, parent := P} = E} <- tab(),
                                                       is_integer(Id), K =:= Kind, Id >= Start,
                                                       Parent =:= any orelse P =:= Parent])],
    case length(All) > Max of
        true -> {lists:sublist(All, Max), false};
        false -> {All, true}
    end.

-doc "某个实体的直接子实体（按 id 升序）。".
-spec children(id(), kind()) -> [entry()].
children(Parent, Kind) ->
    element(1, list(Kind, Parent, 0, 16#7fffffff)).

-doc "按名字找实体（例如服务端按名字找自己的 server 实体）。".
-spec find(kind(), unicode:chardata()) -> id().
find(Kind, Name) ->
    B = unicode:characters_to_binary(Name),
    case [Id || {Id, #{kind := K, name := N}} <- tab(), is_integer(Id), K =:= Kind, N =:= B] of
        [] -> 0;
        Ids -> lists:max(Ids)
    end.

tab() ->
    try ets:tab2list(?TAB)
    catch error:badarg -> []
    end.

trace_of(Id, #{created := C}) ->
    {N, Events} = case ets:lookup(?TAB, {trace, Id}) of
                      [{_, N0, Es}] -> {N0, lists:reverse(Es)};
                      [] -> {0, []}
                  end,
    #{num_events_logged => N, creation_timestamp => timestamp(C), events => Events}.

%%--------------------------------------------------------------------
%% 调用计数

-spec call_counters() -> counters:counters_ref().
call_counters() -> counters:new(4, [write_concurrency]).

-spec call_started(counters:counters_ref()) -> ok.
call_started(C) ->
    counters:add(C, 1, 1),
    counters:put(C, 4, now_ns()).

-spec call_ended(counters:counters_ref(), boolean()) -> ok.
call_ended(C, true) -> counters:add(C, 2, 1);
call_ended(C, false) -> counters:add(C, 3, 1).

-doc "`ChannelData` / `ServerData` 里的计数字段。".
-spec call_data(counters:counters_ref()) -> map().
call_data(C) ->
    M = #{calls_started => counters:get(C, 1), calls_succeeded => counters:get(C, 2),
          calls_failed => counters:get(C, 3)},
    case counters:get(C, 4) of
        0 -> M;
        T -> M#{last_call_started_timestamp => timestamp(T)}
    end.

%%--------------------------------------------------------------------
%% 转换

-spec now_ns() -> integer().
now_ns() -> os:system_time(nanosecond).

-doc "系统时间纳秒 → `google.protobuf.Timestamp`。".
-spec timestamp(integer()) -> map().
timestamp(Ns) -> #{seconds => Ns div 1000000000, nanos => Ns rem 1000000000}.

-doc "`{Ip, Port}` / `{local, Path}` → `Address`（无法表示时 `undefined`）。".
-spec address(term()) -> map() | undefined.
address({Ip, Port}) when is_tuple(Ip), tuple_size(Ip) =:= 4; is_tuple(Ip), tuple_size(Ip) =:= 8 ->
    Bytes = case Ip of
                {A, B, C, D} -> <<A, B, C, D>>;
                _ -> << <<X:16>> || X <- tuple_to_list(Ip) >>
            end,
    #{address => {tcpip_address, #{ip_address => Bytes, port => Port}}};
address({local, Path}) ->
    #{address => {uds_address, #{filename => unicode:characters_to_binary(Path)}}};
address({unix, Path}) ->
    address({local, Path});
address(_) ->
    undefined.

-doc "连接状态原子 → `ChannelConnectivityState`。".
-spec state(atom()) -> map().
state(idle) -> #{state => 'IDLE'};
state(connecting) -> #{state => 'CONNECTING'};
state(ready) -> #{state => 'READY'};
state(transient_failure) -> #{state => 'TRANSIENT_FAILURE'};
state(shutdown) -> #{state => 'SHUTDOWN'};
state(_) -> #{state => 'UNKNOWN'}.

%%--------------------------------------------------------------------

-doc false.
init([]) ->
    _ = ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]),
    {ok, #{next => 1, mons => #{}}}.

-doc false.
handle_call({register, Kind, Parent, Name, Data, Owner}, _From, #{next := Id, mons := Ms} = S) ->
    true = ets:insert(?TAB, {Id, #{id => Id, kind => Kind, parent => Parent, name => Name, pid => Owner,
                                   data => Data, created => now_ns()}}),
    M = monitor(process, Owner),
    {reply, Id, S#{next := Id + 1, mons := Ms#{M => Id}}}.

-doc false.
handle_cast({unregister, Id}, #{mons := Ms} = S) ->
    remove(Id),
    {noreply, S#{mons := maps:filter(fun(M, I) -> I =/= Id orelse not demonitor(M, [flush]) end, Ms)}};
handle_cast({trace, Id, Severity, Desc, Child, Ts}, S) ->
    case ets:member(?TAB, Id) of
        true ->
            Ev0 = #{description => Desc, timestamp => timestamp(Ts),
                    severity => case Severity of
                                    info -> 'CT_INFO';
                                    warning -> 'CT_WARNING';
                                    error -> 'CT_ERROR';
                                    _ -> 'CT_UNKNOWN'
                                end},
            Ev = case Child of
                     {channel, C} -> Ev0#{child_ref => {channel_ref, #{channel_id => C}}};
                     {subchannel, C} -> Ev0#{child_ref => {subchannel_ref, #{subchannel_id => C}}};
                     undefined -> Ev0
                 end,
            {N, Es} = case ets:lookup(?TAB, {trace, Id}) of
                          [{_, N0, Es0}] -> {N0, Es0};
                          [] -> {0, []}
                      end,
            true = ets:insert(?TAB, {{trace, Id}, N + 1, lists:sublist([Ev | Es], ?MAX_EVENTS)});
        false ->
            ok
    end,
    {noreply, S}.

-doc false.
handle_info({'DOWN', M, process, _, _}, #{mons := Ms} = S) ->
    case maps:take(M, Ms) of
        {Id, Ms1} -> remove(Id), {noreply, S#{mons := Ms1}};
        error -> {noreply, S}
    end;
handle_info(_Msg, S) ->
    {noreply, S}.

remove(Id) ->
    ets:delete(?TAB, Id),
    ets:delete(?TAB, {trace, Id}).
