-module(bg_timeout).
-moduledoc """
`grpc-timeout`（PROTOCOL-HTTP2.md "Timeout"）：`TimeoutValue TimeoutUnit`，值是最多 8 位的
正整数，单位 `H M S m u n`。

- 编码：从最细的单位开始，选第一个能放进 8 位的单位；换到更粗的单位时**向上取整**
  （不让对端看到比实际更短的超时）；超过 `99999999H` 就封顶；`0` 编成 `0n`（已到期）。
- 解码：拒绝空值、超过 8 位、负数、未知单位；结果是纳秒。
- deadline 是单调时钟毫秒（`erlang:monotonic_time(millisecond)`）或 `infinity`；
  `infinity` 不发这个头（不偷偷加缺省超时，grpc-common.md §9.1）。
""".

-export([encode/1, encode/2, decode/1, deadline/1, remaining/1, to_header/1, from_header/1]).

-define(MAX, 99999999).

-doc "毫秒 → 头的值。".
-spec encode(non_neg_integer()) -> binary().
encode(Ms) -> encode(Ms, millisecond).

-doc "任意 Erlang 时间单位的时长 → 头的值。负数报 badarg。".
-spec encode(non_neg_integer(), erlang:time_unit()) -> binary().
encode(T, Unit) when is_integer(T), T >= 0 ->
    Ns = erlang:convert_time_unit(T, Unit, nanosecond),
    pick(Ns, [{1, $n}, {1000, $u}, {1000000, $m}, {1000000000, $S}, {60000000000, $M}, {3600000000000, $H}]);
encode(T, Unit) -> erlang:error(badarg, [T, Unit]).

pick(Ns, [{Div, U} | Rest]) ->
    V = ceil_div(Ns, Div),
    case V =< ?MAX of
        true -> <<(integer_to_binary(V))/binary, U>>;
        false when Rest =:= [] -> <<(integer_to_binary(?MAX))/binary, U>>;
        false -> pick(Ns, Rest)
    end.

ceil_div(A, B) -> (A + B - 1) div B.

-doc "头的值 → 纳秒。".
-spec decode(binary()) -> {ok, non_neg_integer()} | error.
decode(B) when is_binary(B), byte_size(B) >= 2, byte_size(B) =< 9 ->
    N = byte_size(B) - 1,
    <<Digits:N/binary, U>> = B,
    case {digits(Digits), unit(U)} of
        {true, Mul} when is_integer(Mul) -> {ok, binary_to_integer(Digits) * Mul};
        _ -> error
    end;
decode(_) -> error.

digits(<<>>) -> true;
digits(<<C, R/binary>>) when C >= $0, C =< $9 -> digits(R);
digits(_) -> false.

unit($n) -> 1;
unit($u) -> 1000;
unit($m) -> 1000000;
unit($S) -> 1000000000;
unit($M) -> 60000000000;
unit($H) -> 3600000000000;
unit(_) -> error.

-doc "从现在起 Ms 毫秒后的 deadline；`infinity` 原样。".
-spec deadline(non_neg_integer() | infinity) -> beamai_grpc:deadline().
deadline(infinity) -> infinity;
deadline(Ms) when is_integer(Ms), Ms >= 0 -> erlang:monotonic_time(millisecond) + Ms.

-doc "剩余毫秒（不小于 0）。".
-spec remaining(beamai_grpc:deadline()) -> non_neg_integer() | infinity.
remaining(infinity) -> infinity;
remaining(D) -> max(0, D - erlang:monotonic_time(millisecond)).

-doc "deadline → 头的值；`infinity` 时 `undefined`（不发头）。".
-spec to_header(beamai_grpc:deadline()) -> binary() | undefined.
to_header(infinity) -> undefined;
to_header(D) -> encode(remaining(D)).

-doc "头的值（或 `undefined`）→ deadline；不足一毫秒的向上取整。".
-spec from_header(binary() | undefined) -> {ok, beamai_grpc:deadline()} | error.
from_header(undefined) -> {ok, infinity};
from_header(B) ->
    case decode(B) of
        {ok, Ns} -> {ok, erlang:monotonic_time(millisecond) + ceil_div(Ns, 1000000)};
        error -> error
    end.
