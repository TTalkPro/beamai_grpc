-module(bpb_wkt).
-moduledoc """
Well-known types 的帮助函数（designs/protobuf-runtime.md §2）。消息都是生成代码的 map 形状
（`#{seconds => S, nanos => N}` 等）。

- Timestamp：与系统时间 / `calendar:datetime()` 互转，RFC 3339 文本；
- Duration：与毫秒 / 纳秒互转，`"1.5s"` 文本；
- Struct / Value / ListValue：与普通 Erlang 项（JSON 形状）互转；
- FieldMask：路径的 snake_case ↔ lowerCamelCase。
""".

-export([timestamp_now/0, timestamp_from_system_time/2, timestamp_to_system_time/2,
         timestamp_from_datetime/1, timestamp_to_datetime/1,
         format_timestamp/2, parse_timestamp/1,
         duration_from/2, duration_to/2, format_duration/2, parse_duration/1,
         struct_from_term/1, struct_to_term/1, value_from_term/1, value_to_term/1,
         snake_to_camel/1, camel_to_snake/1]).

-define(NANOS, 1000000000).
-define(EPOCH, 62167219200).
-define(TS_MIN, -62135596800).
-define(TS_MAX, 253402300799).
-define(DUR_MAX, 315576000000).

-type timestamp() :: #{seconds => integer(), nanos => integer()}.
-type duration() :: #{seconds => integer(), nanos => integer()}.
-export_type([timestamp/0, duration/0]).

%%--------------------------------------------------------------------
%% Timestamp

-doc "当前时间。".
-spec timestamp_now() -> timestamp().
timestamp_now() -> timestamp_from_system_time(os:system_time(nanosecond), nanosecond).

-doc "系统时间（指定单位）→ Timestamp。".
-spec timestamp_from_system_time(integer(), erlang:time_unit()) -> timestamp().
timestamp_from_system_time(T, Unit) ->
    Ns = erlang:convert_time_unit(T, Unit, nanosecond),
    #{seconds => floor_div(Ns, ?NANOS), nanos => floor_mod(Ns, ?NANOS)}.

-doc "Timestamp → 系统时间（指定单位）。".
-spec timestamp_to_system_time(timestamp(), erlang:time_unit()) -> integer().
timestamp_to_system_time(Ts, Unit) ->
    Ns = maps:get(seconds, Ts, 0) * ?NANOS + maps:get(nanos, Ts, 0),
    erlang:convert_time_unit(Ns, nanosecond, Unit).

-doc "UTC 的 `calendar:datetime()` → Timestamp。".
-spec timestamp_from_datetime(calendar:datetime()) -> timestamp().
timestamp_from_datetime(DT) ->
    #{seconds => calendar:datetime_to_gregorian_seconds(DT) - ?EPOCH, nanos => 0}.

-doc "Timestamp → UTC 的 `calendar:datetime()`（舍去纳秒）。".
-spec timestamp_to_datetime(timestamp()) -> calendar:datetime().
timestamp_to_datetime(Ts) ->
    calendar:gregorian_seconds_to_datetime(maps:get(seconds, Ts, 0) + ?EPOCH).

-doc "RFC 3339 文本（UTC，`Z`；小数位 0 / 3 / 6 / 9）。超出 0001～9999 年报错。".
-spec format_timestamp(integer(), integer()) -> binary().
format_timestamp(S, N) when S >= ?TS_MIN, S =< ?TS_MAX, N >= 0, N < ?NANOS ->
    {{Y, Mo, D}, {H, Mi, Se}} = calendar:gregorian_seconds_to_datetime(S + ?EPOCH),
    iolist_to_binary([io_lib:format("~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0B", [Y, Mo, D, H, Mi, Se]),
                      frac(N), "Z"]);
format_timestamp(S, N) ->
    erlang:error({protobuf_json, out_of_range, #{type => 'google.protobuf.Timestamp', seconds => S, nanos => N}}).

-doc "解析 RFC 3339 文本（`Z` 或 `±HH:MM` 时区，小数 1～9 位）。".
-spec parse_timestamp(binary()) -> {ok, integer(), integer()} | error.
parse_timestamp(B) ->
    Re = "^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\\.([0-9]{1,9}))?(Z|([+-])([0-9]{2}):([0-9]{2}))$",
    case re:run(B, Re, [{capture, all, binary}]) of
        {match, [_, Y, Mo, D, H, Mi, Se | Rest]} ->
            [Yi, Moi, Di, Hi, Mii, Sei] = [binary_to_integer(X) || X <- [Y, Mo, D, H, Mi, Se]],
            {Frac, Zone} = case Rest of
                               [_, F, Z | ZR] -> {F, [Z | ZR]};
                               [] -> {<<>>, [<<"Z">>]}
                           end,
            Offset = case Zone of
                         [<<"Z">> | _] -> 0;
                         [_, Sign, OH, OM] ->
                             V = binary_to_integer(OH) * 3600 + binary_to_integer(OM) * 60,
                             case Sign of <<"+">> -> V; <<"-">> -> -V end
                     end,
            case calendar:valid_date(Yi, Moi, Di) andalso Hi < 24 andalso Mii < 60 andalso Sei < 60
                andalso Yi >= 1 of
                false -> error;
                true ->
                    S = calendar:datetime_to_gregorian_seconds({{Yi, Moi, Di}, {Hi, Mii, Sei}}) - ?EPOCH - Offset,
                    N = frac_nanos(Frac),
                    case S >= ?TS_MIN andalso S =< ?TS_MAX of
                        true -> {ok, S, N};
                        false -> error
                    end
            end;
        _ -> error
    end.

%%--------------------------------------------------------------------
%% Duration

-doc "时长（指定单位）→ Duration。".
-spec duration_from(integer(), erlang:time_unit()) -> duration().
duration_from(T, Unit) ->
    Ns = erlang:convert_time_unit(T, Unit, nanosecond),
    #{seconds => Ns div ?NANOS, nanos => Ns rem ?NANOS}.

-doc "Duration → 时长（指定单位）。".
-spec duration_to(duration(), erlang:time_unit()) -> integer().
duration_to(D, Unit) ->
    erlang:convert_time_unit(maps:get(seconds, D, 0) * ?NANOS + maps:get(nanos, D, 0), nanosecond, Unit).

-doc "`\"1.5s\"` 形式（小数位 0 / 3 / 6 / 9）；超出 ±10000 年或秒与纳秒符号不一致报错。".
-spec format_duration(integer(), integer()) -> binary().
format_duration(S, N) when abs(S) =< ?DUR_MAX, abs(N) < ?NANOS,
                           (S >= 0 andalso N >= 0) orelse (S =< 0 andalso N =< 0) ->
    Sign = case S < 0 orelse N < 0 of true -> "-"; false -> "" end,
    iolist_to_binary([Sign, integer_to_list(abs(S)), frac(abs(N)), "s"]);
format_duration(S, N) ->
    erlang:error({protobuf_json, out_of_range, #{type => 'google.protobuf.Duration', seconds => S, nanos => N}}).

-doc "解析 `\"-1.5s\"` 形式。".
-spec parse_duration(binary()) -> {ok, integer(), integer()} | error.
parse_duration(B) ->
    case re:run(B, "^(-)?([0-9]+)(\\.([0-9]{1,9}))?s$", [{capture, all, binary}]) of
        {match, [_, Neg, Sec | Rest]} ->
            Frac = case Rest of [_, F] -> F; [] -> <<>> end,
            S = binary_to_integer(Sec),
            N = frac_nanos(Frac),
            case S =< ?DUR_MAX of
                false -> error;
                true when Neg =:= <<"-">> -> {ok, -S, -N};
                true -> {ok, S, N}
            end;
        _ -> error
    end.

frac(0) -> "";
frac(N) when N rem 1000000 =:= 0 -> io_lib:format(".~3..0B", [N div 1000000]);
frac(N) when N rem 1000 =:= 0 -> io_lib:format(".~6..0B", [N div 1000]);
frac(N) -> io_lib:format(".~9..0B", [N]).

frac_nanos(<<>>) -> 0;
frac_nanos(F) -> binary_to_integer(F) * pow10(9 - byte_size(F)).

pow10(0) -> 1;
pow10(N) -> 10 * pow10(N - 1).

floor_div(A, B) -> (A - floor_mod(A, B)) div B.
floor_mod(A, B) -> ((A rem B) + B) rem B.

%%--------------------------------------------------------------------
%% Struct / Value

-doc "JSON 形状的 map（键为二进制）→ Struct。".
-spec struct_from_term(map()) -> map().
struct_from_term(M) -> #{fields => maps:map(fun(_, V) -> value_from_term(V) end, M)}.

-doc "Struct → JSON 形状的 map。".
-spec struct_to_term(map()) -> map().
struct_to_term(S) -> maps:map(fun(_, V) -> value_to_term(V) end, maps:get(fields, S, #{})).

-doc "JSON 形状的项（`null`、布尔、数、二进制、列表、map）→ Value。".
-spec value_from_term(term()) -> map().
value_from_term(null) -> #{kind => {null_value, 'NULL_VALUE'}};
value_from_term(B) when is_boolean(B) -> #{kind => {bool_value, B}};
value_from_term(N) when is_number(N) -> #{kind => {number_value, float(N)}};
value_from_term(B) when is_binary(B) -> #{kind => {string_value, B}};
value_from_term(L) when is_list(L) -> #{kind => {list_value, #{values => [value_from_term(X) || X <- L]}}};
value_from_term(M) when is_map(M) -> #{kind => {struct_value, struct_from_term(M)}}.

-doc "Value → JSON 形状的项。".
-spec value_to_term(map()) -> term().
value_to_term(#{kind := {null_value, _}}) -> null;
value_to_term(#{kind := {struct_value, S}}) -> struct_to_term(S);
value_to_term(#{kind := {list_value, L}}) -> [value_to_term(X) || X <- maps:get(values, L, [])];
value_to_term(#{kind := {_, V}}) -> V;
value_to_term(#{}) -> null.

%%--------------------------------------------------------------------
%% FieldMask 路径

-doc "`foo_bar.baz_qux` → `fooBar.bazQux`。不能无损转换的路径（含大写、`_` 后不是小写字母）报错。".
-spec snake_to_camel(binary()) -> binary().
snake_to_camel(P) -> s2c(P, <<>>, P).

s2c(<<>>, Acc, _P) -> Acc;
s2c(<<$_, C, R/binary>>, Acc, P) when C >= $a, C =< $z -> s2c(R, <<Acc/binary, (C - 32)>>, P);
s2c(<<$_, _/binary>>, _Acc, P) -> bad_path(P);
s2c(<<C, _/binary>>, _Acc, P) when C >= $A, C =< $Z -> bad_path(P);
s2c(<<C, R/binary>>, Acc, P) -> s2c(R, <<Acc/binary, C>>, P).

bad_path(P) -> erlang:error({protobuf_json, bad_field_mask, #{path => P}}).

-doc "`fooBar.bazQux` → `foo_bar.baz_qux`；含 `_` 的不是合法的 JSON 路径。".
-spec camel_to_snake(binary()) -> {ok, binary()} | error.
camel_to_snake(P) -> c2s(P, <<>>).

c2s(<<>>, Acc) -> {ok, Acc};
c2s(<<$_, _/binary>>, _Acc) -> error;
c2s(<<C, R/binary>>, Acc) when C >= $A, C =< $Z -> c2s(R, <<Acc/binary, $_, (C + 32)>>);
c2s(<<C, R/binary>>, Acc) -> c2s(R, <<Acc/binary, C>>).
