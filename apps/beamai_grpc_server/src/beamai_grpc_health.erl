-module(beamai_grpc_health).
-moduledoc """
`grpc.health.v1.Health`（grpc-server.md §9，grpc/doc/health-checking.md）。

服务端选项 `health => true` 时自动注册：启动时整个 server（服务名 `""`）和每个已注册的服务置为
`serving`；`beamai_grpc_server:stop/1` 先把它们全部置为 `not_serving`（Watch 的客户端会先收到），
再停监听。用 `set_status/3` 改：

```erlang
beamai_grpc_health:set_status(my_server, <<"helloworld.Greeter">>, not_serving).
```

- 状态放在 ets（`{Server, Service} → Status`），按 server 名分开；`service_unknown` 等于删掉；
- `Check`：没有登记的服务回 `NOT_FOUND`；`List`：这个 server 的全部状态；
- `Watch`：先发当前状态（没有登记的是 `SERVICE_UNKNOWN`），之后每次变化发一条（与上一条相同的
  不发）。server 停机时发 `NOT_SERVING` 后以 `unavailable` 结束，不拖住优雅停机。

本模块同时是登记 Watch 订阅的进程（`beamai_grpc_server` 应用的监督树里），订阅者退出时自动清掉。
""".
-behaviour(gen_server).

-export([set_status/3, status/2, statuses/1]).
-export([check/2, list/2, watch/2]).
-export([start_link/0, init_server/2, shutdown/1, clear/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-type status() :: serving | not_serving | service_unknown.
-export_type([status/0]).

-define(TAB, ?MODULE).

%%--------------------------------------------------------------------
%% API

-doc "改一个服务的状态（`<<>>` 表示整个 server）；`service_unknown` 删掉这条。".
-spec set_status(atom(), binary(), status()) -> ok.
set_status(Server, Service, Status) when Status =:= serving; Status =:= not_serving;
                                         Status =:= service_unknown ->
    gen_server:call(?MODULE, {set, Server, iolist_to_binary(Service), Status}).

-doc "当前状态；没有登记的是 `service_unknown`。".
-spec status(atom(), binary()) -> status().
status(Server, Service) ->
    case ets:lookup(?TAB, {Server, iolist_to_binary(Service)}) of
        [{_, St}] -> St;
        [] -> service_unknown
    end.

-spec statuses(atom()) -> #{binary() => serving | not_serving}.
statuses(Server) ->
    maps:from_list(ets:select(?TAB, [{{{Server, '$1'}, '$2'}, [], [{{'$1', '$2'}}]}])).

%%--------------------------------------------------------------------
%% 服务实现（grpc_health_v1_health_pb 的 grpc.health.v1.Health）

-doc false.
check(#{} = Req, Ctx) ->
    Service = maps:get(service, Req, <<>>),
    case status(bgs_ctx:server(Ctx), Service) of
        service_unknown -> {error, bg_error:new(not_found, <<"unknown service">>)};
        St -> {ok, #{status => wire(St)}, Ctx}
    end.

-doc false.
list(_Req, Ctx) ->
    {ok, #{statuses => #{S => #{status => wire(St)} || S := St <- statuses(bgs_ctx:server(Ctx))}}, Ctx}.

-doc false.
watch(#{} = Req, Stream) ->
    Server = bgs_ctx:server(bgs_stream_ref:ctx(Stream)),
    Service = maps:get(service, Req, <<>>),
    {Ref, St} = gen_server:call(?MODULE, {watch, self(), Server, Service}),
    case bgs_stream_ref:send(Stream, #{status => wire(St)}) of
        ok -> watch_loop(Stream, Ref, St);
        Err -> Err
    end.

watch_loop(Stream, Ref, Last) ->
    receive
        {?MODULE, Ref, shutdown} ->
            _ = Last =/= not_serving andalso bgs_stream_ref:send(Stream, #{status => wire(not_serving)}),
            {error, bg_error:new(unavailable, <<"server is shutting down">>)};
        {?MODULE, Ref, Last} ->
            watch_loop(Stream, Ref, Last);
        {?MODULE, Ref, St} ->
            case bgs_stream_ref:send(Stream, #{status => wire(St)}) of
                ok -> watch_loop(Stream, Ref, St);
                Err -> Err
            end
    end.

wire(serving) -> 'SERVING';
wire(not_serving) -> 'NOT_SERVING';
wire(service_unknown) -> 'SERVICE_UNKNOWN'.

%%--------------------------------------------------------------------
%% 给 beamai_grpc_server 用

-doc false.
-spec start_link() -> gen_server:start_ret().
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% 启动时：整个 server 和每个服务置为 serving（已经设过的不动）。
-doc false.
-spec init_server(atom(), [binary()]) -> ok.
init_server(Server, Services) ->
    gen_server:call(?MODULE, {init_server, Server, [<<>> | Services]}).

%% 停机开始：全部置为 not_serving，Watch 流发完后结束。
-doc false.
-spec shutdown(atom()) -> ok.
shutdown(Server) -> gen_server:call(?MODULE, {shutdown, Server}).

%% 停机结束：删掉这个 server 的全部状态。
-doc false.
-spec clear(atom()) -> ok.
clear(Server) -> gen_server:call(?MODULE, {clear, Server}).

%%--------------------------------------------------------------------

init([]) ->
    _ = ets:new(?TAB, [named_table, protected, {read_concurrency, true}]),
    %% 订阅：{Server, Service} => #{Pid => Ref}；监视：MonRef => {Key, Pid}
    {ok, #{subs => #{}, mons => #{}}}.

handle_call({set, Server, Service, St}, _From, S) ->
    {reply, ok, set(Server, Service, St, S)};
handle_call({init_server, Server, Services}, _From, S) ->
    S1 = lists:foldl(fun(Svc, Acc) ->
                             case ets:member(?TAB, {Server, Svc}) of
                                 true -> Acc;
                                 false -> set(Server, Svc, serving, Acc)
                             end
                     end, S, Services),
    {reply, ok, S1};
handle_call({shutdown, Server}, _From, #{subs := Subs} = S) ->
    S1 = maps:fold(fun(Svc, _, Acc) -> set(Server, Svc, not_serving, Acc) end, S, statuses(Server)),
    [Pid ! {?MODULE, Ref, shutdown} || {Srv, _} := Pids <- Subs, Srv =:= Server, Pid := Ref <- Pids],
    {reply, ok, S1};
handle_call({clear, Server}, _From, S) ->
    ets:match_delete(?TAB, {{Server, '_'}, '_'}),
    {reply, ok, S};
handle_call({watch, Pid, Server, Service}, _From, #{subs := Subs, mons := Mons} = S) ->
    Key = {Server, Service},
    Ref = monitor(process, Pid),
    S1 = S#{subs := Subs#{Key => (maps:get(Key, Subs, #{}))#{Pid => Ref}}, mons := Mons#{Ref => {Key, Pid}}},
    {reply, {Ref, status(Server, Service)}, S1}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({'DOWN', Ref, process, _, _}, #{subs := Subs, mons := Mons} = S) ->
    case maps:take(Ref, Mons) of
        {{Key, Pid}, Mons1} ->
            Pids = maps:remove(Pid, maps:get(Key, Subs, #{})),
            Subs1 = case map_size(Pids) of 0 -> maps:remove(Key, Subs); _ -> Subs#{Key := Pids} end,
            {noreply, S#{subs := Subs1, mons := Mons1}};
        error ->
            {noreply, S}
    end;
handle_info(_Msg, S) -> {noreply, S}.

set(Server, Service, St, #{subs := Subs} = S) ->
    Key = {Server, Service},
    _ = case St of
            service_unknown -> ets:delete(?TAB, Key);
            _ -> ets:insert(?TAB, {Key, St})
        end,
    [Pid ! {?MODULE, Ref, St} || Pid := Ref <- maps:get(Key, Subs, #{})],
    S.
