-module(bg_metadata).
-moduledoc """
metadata（PROTOCOL-HTTP2.md "Custom-Metadata"，grpc-common.md §2）：有序的 `{Key, Value}`
列表，允许重复键；`-bin` 键的值在 API 层是原始字节，base64 只在 wire 层出现。

- 键：`1*( 0-9 / a-z / "_" / "-" / "." )`；
- 保留键（应用不能当 metadata 发、收到时不交给应用）：`:` 开头的伪头、`grpc-` 开头的键、
  `te`、`content-type`、`user-agent`（由库填写，服务端另外给出），以及 HTTP/2 禁止的连接级头
  （`connection` 等）；
- ASCII 值：`%x20-7E`；发送时校验，接收时规范要求不能因此报错——去掉首尾空白后原样接受；
- `-bin` 值：发送用不带 padding 的标准 base64；接收时有无 padding 都接受，先按 `,`
  拆分再逐个解码（重复键可能被中间设备合并成一个），解不开的值丢掉；
- 大小：按 `SETTINGS_MAX_HEADER_LIST_SIZE` 的算法，wire 形态的 name + value + 32。
""".

-export([new/0, get/2, get/3, get_all/2, put/3, add/3, delete/2, merge/2, keys/1,
         valid_key/1, valid_value/1, is_binary_key/1, is_reserved/1,
         to_headers/1, from_headers/1, validate/1, size/1, wire_size/1, trim/1]).

-type metadata() :: beamai_grpc:metadata().

-spec new() -> metadata().
new() -> [].

-doc "第一个值。".
-spec get(binary(), metadata()) -> binary() | undefined.
get(K, Md) -> get(K, Md, undefined).

-spec get(binary(), metadata(), Default) -> binary() | Default.
get(K, Md, Default) ->
    case lists:keyfind(K, 1, Md) of
        {K, V} -> V;
        false -> Default
    end.

-doc "全部值，保持顺序。".
-spec get_all(binary(), metadata()) -> [binary()].
get_all(K, Md) -> [V || {K1, V} <- Md, K1 =:= K].

-doc "替换这个键的全部值（放在第一次出现的位置，没有就追加）。".
-spec put(binary(), binary(), metadata()) -> metadata().
put(K, V, Md) ->
    case lists:keymember(K, 1, Md) of
        true -> put_first(K, V, Md);
        false -> Md ++ [{K, V}]
    end.

put_first(K, V, [{K, _} | R]) -> [{K, V} | [E || {K1, _} = E <- R, K1 =/= K]];
put_first(K, V, [E | R]) -> [E | put_first(K, V, R)].

-doc "追加一个值。".
-spec add(binary(), binary(), metadata()) -> metadata().
add(K, V, Md) -> Md ++ [{K, V}].

-spec delete(binary(), metadata()) -> metadata().
delete(K, Md) -> [E || {K1, _} = E <- Md, K1 =/= K].

-doc "追加合并（不去重）。".
-spec merge(metadata(), metadata()) -> metadata().
merge(A, B) -> A ++ B.

-spec keys(metadata()) -> [binary()].
keys(Md) -> lists:usort([K || {K, _} <- Md]).

%%--------------------------------------------------------------------

-doc "键是否合法（`1*( 0-9 / a-z / _ / - / . )`）。".
-spec valid_key(binary()) -> boolean().
valid_key(<<>>) -> false;
valid_key(K) when is_binary(K) -> key_chars(K);
valid_key(_) -> false.

key_chars(<<>>) -> true;
key_chars(<<C, R/binary>>) when C >= $0, C =< $9; C >= $a, C =< $z; C =:= $_; C =:= $-; C =:= $. ->
    key_chars(R);
key_chars(_) -> false.

-doc "ASCII 值是否合法（`%x20-7E`，可以为空）。".
-spec valid_value(binary()) -> boolean().
valid_value(<<>>) -> true;
valid_value(<<C, R/binary>>) when C >= 16#20, C =< 16#7E -> valid_value(R);
valid_value(_) -> false.

-spec is_binary_key(binary()) -> boolean().
is_binary_key(K) ->
    S = byte_size(K),
    S > 4 andalso binary:part(K, S - 4, 4) =:= <<"-bin">>.

-doc "保留键：伪头、`grpc-*`、`te`、`content-type`、`user-agent`、连接级头。".
-spec is_reserved(binary()) -> boolean().
is_reserved(<<$:, _/binary>>) -> true;
is_reserved(<<"grpc-", _/binary>>) -> true;
is_reserved(K) ->
    lists:member(K, [<<"te">>, <<"content-type">>, <<"user-agent">>, <<"connection">>, <<"keep-alive">>,
                     <<"proxy-connection">>, <<"transfer-encoding">>, <<"upgrade">>, <<"host">>]).

-doc "发送前校验：键合法、不是保留键、ASCII 值合法。".
-spec validate(metadata()) -> ok | {error, {invalid_key | reserved_key | invalid_value, binary()}}.
validate([]) -> ok;
validate([{K, V} | R]) when is_binary(K), is_binary(V) ->
    case {valid_key(K), is_reserved(K)} of
        {false, _} -> {error, {invalid_key, K}};
        {true, true} -> {error, {reserved_key, K}};
        {true, false} ->
            case is_binary_key(K) orelse valid_value(V) of
                true -> validate(R);
                false -> {error, {invalid_value, K}}
            end
    end;
validate([{K, _} | _]) -> {error, {invalid_key, iolist_to_binary(io_lib:format("~tp", [K]))}};
validate(_) -> {error, {invalid_key, <<>>}}.

-doc "metadata → wire 头（`-bin` 编 base64，不带 padding）。不合法时抛 `{bg_metadata, Reason}`。".
-spec to_headers(metadata()) -> [{binary(), binary()}].
to_headers(Md) ->
    case validate(Md) of
        ok -> [{K, wire_value(K, V)} || {K, V} <- Md];
        {error, Why} -> erlang:error({bg_metadata, Why})
    end.

wire_value(K, V) ->
    case is_binary_key(K) of
        true -> base64:encode(V, #{padding => false});
        false -> V
    end.

-doc "wire 头 → metadata：去掉保留键和非法键，`-bin` 按 `,` 拆分后解码。".
-spec from_headers([{binary(), binary()}]) -> metadata().
from_headers(Hs) ->
    %% 先看是不是保留键（框架的头占大多数），再看键合不合法
    lists:append([from_header(K, V) || {K, V} <- Hs, not is_reserved(K), valid_key(K)]).

from_header(K, V) ->
    case is_binary_key(K) of
        true ->
            [{K, B} || P <- binary:split(V, <<",">>, [global]),
                       {ok, B} <- [b64(trim(P))]];
        false -> [{K, trim(V)}]
    end.

-doc "只去首尾的空格和制表符（头的值不一定是合法 UTF-8，`string:trim/1` 会抛 badarg）。".
-spec trim(binary()) -> binary().
trim(B) -> rtrim(ltrim(B)).

ltrim(<<C, R/binary>>) when C =:= $\s; C =:= $\t -> ltrim(R);
ltrim(B) -> B.

rtrim(<<>>) -> <<>>;
rtrim(B) ->
    case binary:last(B) of
        C when C =:= $\s; C =:= $\t -> rtrim(binary:part(B, 0, byte_size(B) - 1));
        _ -> B
    end.

b64(P) ->
    try {ok, base64:decode(P, #{padding => false})}
    catch error:_ -> error
    end.

-doc "metadata 发出去后的大小：每项 name + value + 32，`-bin` 值按 base64（无 padding）之后的长度。".
-spec size(metadata()) -> non_neg_integer().
size(Md) -> lists:sum([byte_size(K) + value_size(K, V) + 32 || {K, V} <- Md]).

value_size(K, V) ->
    case is_binary_key(K) of
        true -> (byte_size(V) * 4 + 2) div 3;
        false -> byte_size(V)
    end.

-doc "已经是 wire 形态的头列表的大小（name + value + 32）。".
-spec wire_size([{binary(), binary()}]) -> non_neg_integer().
wire_size(Hs) -> lists:sum([byte_size(K) + byte_size(V) + 32 || {K, V} <- Hs]).
