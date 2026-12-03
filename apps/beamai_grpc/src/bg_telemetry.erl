-module(bg_telemetry).
-moduledoc """
telemetry 事件（grpc-common.md §7）。`telemetry` 是可选依赖：没有加载时这里的函数都是空操作
（`code:ensure_loaded/1` 判断一次，结果缓存在 `persistent_term`）；handler 抛异常由 telemetry
自己摘掉，这里再兜一层，事件永远不影响调用本身。

| 事件 | 时机 |
|---|---|
| `[beamai_grpc, server, rpc, start / stop / exception]` | 服务端每个 RPC |
| `[beamai_grpc, client, rpc, start / stop / exception]` | 客户端每个 RPC |
| `[beamai_grpc, client, connection, state_change]` | 连接状态变化 |
| `[beamai_grpc, server, message, received / sent]` | 可选，按 server 配置打开 |

元数据约定：`service`、`method`、`status`、`peer`；stop / exception 的度量带 `duration`
（native 单位），start 带 `monotonic_time` 与 `system_time`。
""".

-export([enabled/0, start/2, stop/3, exception/6, event/3,
         server_rpc/0, client_rpc/0, client_connection/0, server_message/0]).

-define(KEY, {?MODULE, enabled}).

-type prefix() :: [atom()].

-spec server_rpc() -> prefix().
server_rpc() -> [beamai_grpc, server, rpc].

-spec client_rpc() -> prefix().
client_rpc() -> [beamai_grpc, client, rpc].

-spec client_connection() -> prefix().
client_connection() -> [beamai_grpc, client, connection].

-spec server_message() -> prefix().
server_message() -> [beamai_grpc, server, message].

-spec enabled() -> boolean().
enabled() ->
    case persistent_term:get(?KEY, undefined) of
        undefined ->
            E = code:ensure_loaded(telemetry) =:= {module, telemetry},
            persistent_term:put(?KEY, E),
            E;
        E -> E
    end.

-doc "发 `Prefix ++ [start]`，返回开始时间（交给 stop / exception）。".
-spec start(prefix(), map()) -> integer().
start(Prefix, Meta) ->
    T = erlang:monotonic_time(),
    event(Prefix ++ [start], #{monotonic_time => T, system_time => erlang:system_time()}, Meta),
    T.

-spec stop(prefix(), integer(), map()) -> ok.
stop(Prefix, Start, Meta) ->
    event(Prefix ++ [stop], #{duration => erlang:monotonic_time() - Start}, Meta).

-spec exception(prefix(), integer(), error | exit | throw, term(), list(), map()) -> ok.
exception(Prefix, Start, Kind, Reason, Stack, Meta) ->
    event(Prefix ++ [exception], #{duration => erlang:monotonic_time() - Start},
          Meta#{kind => Kind, reason => Reason, stacktrace => Stack}).

-doc "发任意事件。".
-spec event([atom()], map(), map()) -> ok.
event(Name, Measurements, Meta) ->
    case enabled() of
        true ->
            try telemetry:execute(Name, Measurements, Meta)
            catch _:_ -> ok
            end,
            ok;
        false -> ok
    end.
