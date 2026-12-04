-module(bgs_channelz).
-moduledoc """
`grpc.channelz.v1.Channelz`（gRFC A14，designs/channelz.md）。服务端选项 `channelz => true` 时注册。
数据来自 `bg_channelz` 的登记表：本节点所有服务端、监听、server 连接、channel、subchannel、client 连接，
不限于提供这个服务的服务端。

- 分页：`start_*_id` 起（含），`max_results` ≤ 0 时取 100；`end` 表示后面没有了；
- 找不到 id 回 `NOT_FOUND`；`GetSocket` 的 `summary` 为真时只给 ref 与 data（不给地址、安全信息）。
""".

-export([get_top_channels/2, get_servers/2, get_server/2, get_server_sockets/2,
         get_channel/2, get_subchannel/2, get_socket/2]).

-doc false.
get_top_channels(Req, Ctx) ->
    {Es, End} = bg_channelz:list(channel, any, maps:get(start_channel_id, Req, 0), maps:get(max_results, Req, 0)),
    {ok, #{channel => [channel(E) || E <- Es], 'end' => End}, Ctx}.

-doc false.
get_servers(Req, Ctx) ->
    {Es, End} = bg_channelz:list(server, any, maps:get(start_server_id, Req, 0), maps:get(max_results, Req, 0)),
    {ok, #{server => [server(E) || E <- Es], 'end' => End}, Ctx}.

-doc false.
get_server(Req, Ctx) ->
    with(server, maps:get(server_id, Req, 0), Ctx, fun(E) -> #{server => server(E)} end).

-doc false.
get_server_sockets(Req, Ctx) ->
    Id = maps:get(server_id, Req, 0),
    with(server, Id, Ctx,
         fun(_) ->
                 {Es, End} = bg_channelz:list(server_socket, Id, maps:get(start_socket_id, Req, 0),
                                              maps:get(max_results, Req, 0)),
                 #{socket_ref => [ref(E) || E <- Es], 'end' => End}
         end).

-doc false.
get_channel(Req, Ctx) ->
    with(channel, maps:get(channel_id, Req, 0), Ctx, fun(E) -> #{channel => channel(E)} end).

-doc false.
get_subchannel(Req, Ctx) ->
    with(subchannel, maps:get(subchannel_id, Req, 0), Ctx, fun(E) -> #{subchannel => subchannel(E)} end).

-doc false.
get_socket(Req, Ctx) ->
    Summary = maps:get(summary, Req, false),
    with([socket, server_socket, listen_socket], maps:get(socket_id, Req, 0), Ctx,
         fun(E) -> #{socket => socket(E, Summary)} end).

%%--------------------------------------------------------------------

with(Kinds, Id, Ctx, F) ->
    case bg_channelz:lookup(Id) of
        {ok, #{kind := K} = E, Trace} ->
            case is_list(Kinds) andalso lists:member(K, Kinds) orelse K =:= Kinds of
                true -> {ok, F(E#{trace => Trace}), Ctx};
                false -> not_found(Kinds, Id)
            end;
        error ->
            not_found(Kinds, Id)
    end.

not_found(Kinds, Id) ->
    Kind = case Kinds of
               [K | _] -> K;
               K -> K
           end,
    {error, bg_error:new(not_found, io_lib:format("no ~ts with id ~b", [Kind, Id]))}.

%% 查询时的数据：登记的数据函数出错（实体正在退出等）时给空数据
data(#{data := F}) ->
    try F()
    catch _:_ -> #{}
    end.

trace(#{trace := T}) -> T;
trace(#{id := Id}) ->
    case bg_channelz:lookup(Id) of
        {ok, _, T} -> T;
        error -> #{}
    end.

ref(#{kind := K, id := Id, name := N}) ->
    case K of
        channel -> #{channel_id => Id, name => N};
        subchannel -> #{subchannel_id => Id, name => N};
        server -> #{server_id => Id, name => N};
        _ -> #{socket_id => Id, name => N}
    end.

channel(#{id := Id} = E) ->
    #{ref => ref(E), data => (data(E))#{trace => trace(E)},
      subchannel_ref => [ref(S) || S <- bg_channelz:children(Id, subchannel)]}.

subchannel(#{id := Id} = E) ->
    #{ref => ref(E), data => (data(E))#{trace => trace(E)},
      socket_ref => [ref(S) || S <- bg_channelz:children(Id, socket)]}.

server(#{id := Id} = E) ->
    #{ref => ref(E), data => (data(E))#{trace => trace(E)},
      listen_socket => [ref(S) || S <- bg_channelz:children(Id, listen_socket)]}.

%% 数据函数返回 Socket 的字段（data / local / remote / security / remote_name）
socket(E, Summary) ->
    D = data(E),
    S = maps:merge(#{data => #{}}, D),
    Full = maps:filter(fun(_, V) -> V =/= undefined end, S#{ref => ref(E)}),
    case Summary of
        true -> maps:with([ref, data], Full);
        false -> Full
    end.
