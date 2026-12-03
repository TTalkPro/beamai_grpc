-module(bg_status).
-moduledoc """
状态码（statuscodes.md）与映射（grpc-common.md §3）：

- 原子 ↔ 整数 ↔ `grpc-status` 头的值；不认识的整数当 `unknown`；
- HTTP 状态 → gRPC 状态（收不到 `grpc-status` 时用，http-grpc-status-mapping.md）；
- RST_STREAM 错误码 → gRPC 状态（PROTOCOL-HTTP2.md "Errors"）；
- 库自己不应生成的码（statuscodes.md 末尾）。
""".

-export([all/0, to_int/1, from_int/1, to_header/1, from_header/1, name/1,
         from_http/1, from_rst_stream/2, never_generated/0, is_status/1]).

-define(CODES, [{ok, 0}, {cancelled, 1}, {unknown, 2}, {invalid_argument, 3},
                {deadline_exceeded, 4}, {not_found, 5}, {already_exists, 6},
                {permission_denied, 7}, {resource_exhausted, 8}, {failed_precondition, 9},
                {aborted, 10}, {out_of_range, 11}, {unimplemented, 12}, {internal, 13},
                {unavailable, 14}, {data_loss, 15}, {unauthenticated, 16}]).

-doc "17 个状态，按码值排序。".
-spec all() -> [beamai_grpc:status()].
all() -> [S || {S, _} <- ?CODES].

-spec is_status(term()) -> boolean().
is_status(S) -> lists:keymember(S, 1, ?CODES).

-spec to_int(beamai_grpc:status()) -> 0..16.
to_int(S) ->
    {S, N} = lists:keyfind(S, 1, ?CODES),
    N.

-doc "不认识的码（> 16 或负数）当 `unknown`。".
-spec from_int(integer()) -> beamai_grpc:status().
from_int(N) ->
    case lists:keyfind(N, 2, ?CODES) of
        {S, N} -> S;
        false -> unknown
    end.

-doc "`grpc-status` 头的值：十进制，无前导零。".
-spec to_header(beamai_grpc:status()) -> binary().
to_header(S) -> integer_to_binary(to_int(S)).

-doc "解析 `grpc-status`（`1*DIGIT`）；不是数字时 `error`。".
-spec from_header(binary()) -> {ok, beamai_grpc:status()} | error.
from_header(<<>>) -> error;
from_header(B) when is_binary(B) ->
    case all_digits(B) of
        true -> {ok, from_int(binary_to_integer(B))};
        false -> error
    end.

all_digits(<<>>) -> true;
all_digits(<<C, R/binary>>) when C >= $0, C =< $9 -> all_digits(R);
all_digits(_) -> false.

-doc "大写名字（`UNAVAILABLE`），日志和错误消息用。".
-spec name(beamai_grpc:status()) -> binary().
name(S) -> string:uppercase(atom_to_binary(S)).

-doc """
收不到 `grpc-status` 时由 HTTP 状态合成。1xx 返回 `skip`（继续等最终响应）。
200 也返回 `unknown`：200 却没有 `grpc-status` 本身就是错误。
""".
-spec from_http(100..599) -> beamai_grpc:status() | skip.
from_http(N) when N >= 100, N < 200 -> skip;
from_http(400) -> internal;
from_http(401) -> unauthenticated;
from_http(403) -> permission_denied;
from_http(404) -> unimplemented;
from_http(N) when N =:= 429; N =:= 502; N =:= 503; N =:= 504 -> unavailable;
from_http(_) -> unknown.

-doc """
RST_STREAM 错误码（cowlib / gun 的原子，或整数）→ 状态。`STREAM_CLOSED` 没有可传播的流，
返回 `none`。`CANCEL` 由服务端发来是 `cancelled`；由客户端发来是取消调用，也记为 `cancelled`。
第二个参数是发送方（`client | server`），目前只影响 CANCEL 的解释，留作扩展。
""".
-spec from_rst_stream(atom() | non_neg_integer(), client | server) -> beamai_grpc:status() | none.
from_rst_stream(Code, From) when is_integer(Code) -> from_rst_stream(rst_name(Code), From);
from_rst_stream(stream_closed, _) -> none;
from_rst_stream(refused_stream, _) -> unavailable;
from_rst_stream(cancel, _) -> cancelled;
from_rst_stream(enhance_your_calm, _) -> resource_exhausted;
from_rst_stream(inadequate_security, _) -> permission_denied;
from_rst_stream(_, _) -> internal.

rst_name(0) -> no_error;
rst_name(1) -> protocol_error;
rst_name(2) -> internal_error;
rst_name(3) -> flow_control_error;
rst_name(4) -> settings_timeout;
rst_name(5) -> stream_closed;
rst_name(6) -> frame_size_error;
rst_name(7) -> refused_stream;
rst_name(8) -> cancel;
rst_name(9) -> compression_error;
rst_name(10) -> connect_error;
rst_name(11) -> enhance_your_calm;
rst_name(12) -> inadequate_security;
rst_name(13) -> http_1_1_required;
rst_name(_) -> internal_error.

-doc "库自己从不生成、只由应用返回的码（statuscodes.md）。".
-spec never_generated() -> [beamai_grpc:status()].
never_generated() ->
    [invalid_argument, not_found, already_exists, failed_precondition, aborted, out_of_range, data_loss].
