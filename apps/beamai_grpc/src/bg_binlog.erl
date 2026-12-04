-module(bg_binlog).
-moduledoc """
binary logging（gRFC A16，designs/binlog.md）：过滤器、按方法取配置、按调用写 `GrpcLogEntry`。

server / channel 选项 `binary_log => #{filter => Filter, sink => Sink}` 先经 `compile/1` 检查；
每个调用用 `new_call/3` 建调用状态，再按事件调 `client_header/6`、`message/3` 等。调用状态是
`undefined`（没配置，或方法没选中）时这些函数直接返回 `undefined`。

```erlang
{ok, B} = bg_binlog:compile(#{filter => "*", sink => fun(Entry) -> io:format("~p~n", [Entry]) end}),
C0 = bg_binlog:new_call(B, server, <<"/pkg.Svc/Method">>),
C1 = bg_binlog:client_header(C0, Md, <<"/pkg.Svc/Method">>, <<"host">>, 1000, {{127,0,0,1}, 5000}).
```
""".

-export([compile/1, parse_filter/1, config/2, new_call/3,
         client_header/6, server_header/3, message/3, half_close/1, trailer/6, cancel/1]).

-export_type([binlog/0, call/0, filter/0, sink/0]).

-type limits() :: #{h := non_neg_integer() | infinity, m := non_neg_integer() | infinity}.
-type filter() :: #{all := limits() | undefined, services := #{binary() => limits()},
                    methods := #{binary() => limits() | exclude}}.
-type sink() :: fun((binary()) -> any()) | {module(), term()}.
-type binlog() :: #{filter := filter(), sink := sink()}.
-opaque call() :: #{id := pos_integer(), seq := non_neg_integer(), logger := client | server,
                    sink := sink(), h := non_neg_integer() | infinity, m := non_neg_integer() | infinity}.

-define(ALL, #{h => infinity, m => infinity}).

%%====================================================================
%% 配置

-doc "检查 `binary_log` 选项，返回编译后的配置。".
-spec compile(term()) -> {ok, binlog()} | {error, term()}.
compile(#{filter := F, sink := S} = Opt) ->
    case maps:keys(Opt) -- [filter, sink] of
        [] ->
            case valid_sink(S) of
                false -> {error, {bad_sink, S}};
                true ->
                    case parse_filter(F) of
                        {ok, Filter} -> {ok, #{filter => Filter, sink => S}};
                        {error, _} = E -> E
                    end
            end;
        Extra -> {error, {unknown_keys, Extra}}
    end;
compile(Other) ->
    {error, {bad_binary_log, Other}}.

valid_sink(F) when is_function(F, 1) -> true;
valid_sink({M, _}) when is_atom(M) -> true;
valid_sink(_) -> false.

-doc """
解析 A16 过滤器字符串：逗号分隔的 `*`、`服务/*`、`服务/方法`，可带 `{h}` / `{h:N}` / `{m}` / `{m:N}` /
`{h:N;m:M}`；`-服务/方法` 排除。
""".
-spec parse_filter(string() | binary()) -> {ok, filter()} | {error, term()}.
parse_filter(F) when is_list(F) -> parse_filter(unicode:characters_to_binary(F));
parse_filter(F) when is_binary(F) ->
    Items = [string:trim(I) || I <- binary:split(F, <<",">>, [global])],
    try
        {ok, lists:foldl(fun add_item/2, #{all => undefined, services => #{}, methods => #{}},
                         [I || I <- Items, I =/= <<>>])}
    catch throw:{bad_filter, _} = E -> {error, E}
    end;
parse_filter(F) ->
    {error, {bad_filter, F}}.

add_item(<<"-", Name/binary>> = I, Acc) ->
    case binary:match(Name, [<<"{">>, <<"*">>]) of
        nomatch -> put_method(Name, exclude, I, Acc);
        _ -> throw({bad_filter, I})
    end;
add_item(I, Acc) ->
    {Name, Limits} = split_opts(I),
    case Name of
        <<"*">> ->
            maps:get(all, Acc) =:= undefined orelse throw({bad_filter, I}),
            Acc#{all := Limits};
        _ ->
            case binary:split(Name, <<"/">>) of
                [Svc, <<"*">>] when Svc =/= <<>> ->
                    valid_name(Svc) orelse throw({bad_filter, I}),
                    #{services := S} = Acc,
                    is_map_key(Svc, S) andalso throw({bad_filter, I}),
                    Acc#{services := S#{Svc => Limits}};
                [_, _] -> put_method(Name, Limits, I, Acc);
                _ -> throw({bad_filter, I})
            end
    end.

put_method(Name, V, I, #{methods := Ms} = Acc) ->
    case binary:split(Name, <<"/">>) of
        [Svc, M] when Svc =/= <<>>, M =/= <<>> ->
            (valid_name(Svc) andalso valid_name(M)) orelse throw({bad_filter, I}),
            is_map_key(Name, Ms) andalso throw({bad_filter, I}),
            Acc#{methods := Ms#{Name => V}};
        _ -> throw({bad_filter, I})
    end.

valid_name(B) ->
    lists:all(fun(C) -> C =:= $. orelse C =:= $_ orelse (C >= $a andalso C =< $z)
                            orelse (C >= $A andalso C =< $Z) orelse (C >= $0 andalso C =< $9) end,
              binary_to_list(B)).

split_opts(I) ->
    case binary:split(I, <<"{">>) of
        [Name] -> {Name, ?ALL};
        [Name, Rest] ->
            case binary:split(Rest, <<"}">>) of
                [Opts, <<>>] -> {Name, limits(binary:split(Opts, <<";">>, [global]), I)};
                _ -> throw({bad_filter, I})
            end
    end.

%% {h} / {m} 只记一种；{h:N;m:M} 两种都限长
limits([One], I) ->
    case part(One, I) of
        {h, N} -> #{h => N, m => 0};
        {m, N} -> #{h => 0, m => N}
    end;
limits([A, B], I) ->
    case {part(A, I), part(B, I)} of
        {{h, H}, {m, M}} -> #{h => H, m => M};
        _ -> throw({bad_filter, I})
    end;
limits(_, I) ->
    throw({bad_filter, I}).

part(<<K>>, _I) when K =:= $h; K =:= $m -> {list_to_atom([K]), infinity};
part(<<K, $:, N/binary>>, I) when K =:= $h; K =:= $m ->
    try binary_to_integer(N) of
        V when V >= 0 -> {list_to_atom([K]), V};
        _ -> throw({bad_filter, I})
    catch error:badarg -> throw({bad_filter, I})
    end;
part(_, I) ->
    throw({bad_filter, I}).

-doc "方法（`/服务/方法` 或 `服务/方法`）的记录上限；不记录时返回 `none`。优先级：方法 > 服务 > `*`。".
-spec config(filter(), binary()) -> limits() | none.
config(F, <<"/", Path/binary>>) -> config(F, Path);
config(#{all := All, services := Ss, methods := Ms}, Path) ->
    case Ms of
        #{Path := exclude} -> none;
        #{Path := L} -> L;
        #{} ->
            Svc = case binary:split(Path, <<"/">>) of
                      [S, _] -> S;
                      _ -> Path
                  end,
            case Ss of
                #{Svc := L} -> L;
                #{} when All =:= undefined -> none;
                #{} -> All
            end
    end.

-doc "建一个调用的记录状态；没配置或方法没选中时返回 `undefined`。".
-spec new_call(binlog() | undefined, client | server, binary()) -> call() | undefined.
new_call(undefined, _Logger, _Path) -> undefined;
new_call(#{filter := F, sink := S}, Logger, Path) ->
    case config(F, Path) of
        none -> undefined;
        #{h := H, m := M} ->
            #{id => erlang:unique_integer([positive, monotonic]), seq => 0, logger => Logger,
              sink => S, h => H, m => M}
    end.

%%====================================================================
%% 事件

-doc "CLIENT_HEADER。`Timeout` 是剩余毫秒（`infinity` / `undefined` 不填）；`Peer` 只有服务端填。".
-spec client_header(call() | undefined, list(), binary(), binary() | undefined,
                    non_neg_integer() | infinity | undefined, term()) -> call() | undefined.
client_header(undefined, _Md, _Path, _Auth, _Timeout, _Peer) -> undefined;
client_header(#{h := H} = C, Md, Path, Auth, Timeout, Peer) ->
    {MdE, Trunc} = metadata(Md, H),
    P0 = #{metadata => MdE, method_name => Path},
    P1 = case Auth of
             undefined -> P0;
             _ -> P0#{authority => Auth}
         end,
    P = case Timeout of
            T when is_integer(T) -> P1#{timeout => #{seconds => T div 1000, nanos => (T rem 1000) * 1000000}};
            _ -> P1
        end,
    emit(C, 'EVENT_TYPE_CLIENT_HEADER', {client_header, P}, Trunc, Peer).

-doc "SERVER_HEADER。`Peer` 只有客户端填。".
-spec server_header(call() | undefined, list(), term()) -> call() | undefined.
server_header(undefined, _Md, _Peer) -> undefined;
server_header(#{h := H} = C, Md, Peer) ->
    {MdE, Trunc} = metadata(Md, H),
    emit(C, 'EVENT_TYPE_SERVER_HEADER', {server_header, #{metadata => MdE}}, Trunc, Peer).

-doc "CLIENT_MESSAGE / SERVER_MESSAGE：序列化后、压缩前的字节。".
-spec message(call() | undefined, client | server, iodata()) -> call() | undefined.
message(undefined, _From, _Data) -> undefined;
message(#{m := M} = C, From, Data) ->
    Bin = iolist_to_binary(Data),
    Len = byte_size(Bin),
    {Kept, Trunc} = case M of
                        infinity -> {Bin, false};
                        _ when Len =< M -> {Bin, false};
                        _ -> {binary_part(Bin, 0, M), true}
                    end,
    Type = case From of
               client -> 'EVENT_TYPE_CLIENT_MESSAGE';
               server -> 'EVENT_TYPE_SERVER_MESSAGE'
           end,
    emit(C, Type, {message, #{length => Len, data => Kept}}, Trunc, undefined).

-doc "CLIENT_HALF_CLOSE。".
-spec half_close(call() | undefined) -> call() | undefined.
half_close(undefined) -> undefined;
half_close(C) -> emit(C, 'EVENT_TYPE_CLIENT_HALF_CLOSE', none, false, undefined).

-doc "SERVER_TRAILER：状态码（整数或状态原子）、消息、`grpc-status-details-bin` 原始字节、trailer metadata。".
-spec trailer(call() | undefined, beamai_grpc:status() | non_neg_integer(), binary() | undefined,
              binary() | undefined, list(), term()) -> call() | undefined.
trailer(undefined, _Status, _Msg, _Details, _Md, _Peer) -> undefined;
trailer(#{h := H} = C, Status, Msg, Details, Md, Peer) ->
    {MdE, Trunc} = metadata(Md, H),
    Code = case Status of
               I when is_integer(I) -> I;
               A -> bg_status:to_int(A)
           end,
    P0 = #{metadata => MdE, status_code => Code},
    P1 = case Msg of
             M when is_binary(M), M =/= <<>> -> P0#{status_message => M};
             _ -> P0
         end,
    P = case Details of
            D when is_binary(D), D =/= <<>> -> P1#{status_details => D};
            _ -> P1
        end,
    emit(C, 'EVENT_TYPE_SERVER_TRAILER', {trailer, P}, Trunc, Peer).

-doc "CANCEL。".
-spec cancel(call() | undefined) -> call() | undefined.
cancel(undefined) -> undefined;
cancel(C) -> emit(C, 'EVENT_TYPE_CANCEL', none, false, undefined).

%%====================================================================

emit(#{id := Id, seq := Seq0, logger := L, sink := Sink} = C, Type, Payload, Trunc, Peer) ->
    Seq = Seq0 + 1,
    Now = os:system_time(nanosecond),
    E0 = #{timestamp => #{seconds => Now div 1000000000, nanos => Now rem 1000000000},
           call_id => Id, sequence_id_within_call => Seq, type => Type,
           logger => case L of client -> 'LOGGER_CLIENT'; server -> 'LOGGER_SERVER' end,
           payload_truncated => Trunc},
    E1 = case Payload of
             none -> E0;
             _ -> E0#{payload => Payload}
         end,
    E = case address(Peer) of
            undefined -> E1;
            A -> E1#{peer => A}
        end,
    write(Sink, iolist_to_binary(grpc_binlog_v1_binarylog_pb:encode_msg(E, 'grpc.binarylog.v1.GrpcLogEntry'))),
    C#{seq := Seq}.

%% 记录失败不影响调用
write(Sink, Bin) ->
    try
        case Sink of
            F when is_function(F, 1) -> F(Bin);
            {M, A} -> M:write(A, Bin)
        end
    catch Class:Reason ->
        logger:warning("binary log sink failed: ~0p:~0p", [Class, Reason])
    end,
    ok.

%% 只记用户 metadata：grpc- 开头的保留键不记（grpc-trace-bin 除外）；h:N 按条目累加字节数截断
metadata(Md, Limit) ->
    Entries = [#{key => K, value => V} || {K, V} <- Md, keep(K)],
    case Limit of
        infinity -> {#{entry => Entries}, false};
        _ -> take(Entries, Limit, [])
    end.

keep(<<"grpc-trace-bin">>) -> true;
keep(<<"grpc-", _/binary>>) -> false;
keep(_) -> true.

take([], _Left, Acc) -> {#{entry => lists:reverse(Acc)}, false};
take([#{key := K, value := V} = E | Rest], Left, Acc) ->
    case byte_size(K) + byte_size(V) of
        N when N =< Left -> take(Rest, Left - N, [E | Acc]);
        _ -> {#{entry => lists:reverse(Acc)}, true}
    end.

address({{A, B, C, D}, Port}) when is_integer(A), is_integer(B), is_integer(C), is_integer(D) ->
    #{type => 'TYPE_IPV4', address => list_to_binary(inet:ntoa({A, B, C, D})), ip_port => Port};
address({Ip, Port}) when tuple_size(Ip) =:= 8 ->
    #{type => 'TYPE_IPV6', address => list_to_binary(inet:ntoa(Ip)), ip_port => Port};
address({local, Path}) ->
    #{type => 'TYPE_UNIX', address => unicode:characters_to_binary(Path)};
address(_) ->
    undefined.
