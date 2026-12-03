-module(bpb_wire).
-moduledoc """
protobuf wire 格式原语。

生成的代码在热路径上自己内联二进制匹配，本模块服务冷路径（扩展、未知字段、
JSON、解释式编解码）和测试。规范见 protobuf 文档 programming-guides/encoding.md。

错误约定：
- 解码失败抛 `error({protobuf_decode, Reason, Context})`，Context 是 map；
- 编码失败抛 `error({protobuf_encode, Reason, Context})`。
""".

-export([
    %% varint
    encode_varint/1, decode_varint/1,
    encode_zigzag/1, decode_zigzag/1,
    to_int32/1, to_int64/1, to_uint32/1, to_uint64/1,
    %% tag
    encode_tag/2, decode_tag/1, wire_type/1, wire_type_code/1,
    %% 长度前缀
    encode_len/1, decode_len/1,
    %% 标量
    encode_scalar/2, decode_scalar/2, scalar_wire_type/1,
    encode_float/1, decode_float/1, encode_double/1, decode_double/1,
    %% packed
    encode_packed/2, decode_packed/2, packable/1,
    %% 字段整体
    split_field/1, split_field/2, skip_field/3, skip_field/4,
    %% 错误
    decode_error/2, encode_error/2
]).

-export_type([wire_type/0, scalar_type/0, float_value/0, field_number/0]).

-type wire_type() :: varint | i64 | len | sgroup | egroup | i32.
-type scalar_type() :: int32 | int64 | uint32 | uint64 | sint32 | sint64
                     | bool | enum | fixed32 | sfixed32 | float
                     | fixed64 | sfixed64 | double | string | bytes.
-type float_value() :: float() | infinity | '-infinity' | nan.
-type field_number() :: 1..536870911.

-define(MAX_FIELD_NUMBER, 536870911).
-define(DEFAULT_MAX_DEPTH, 100).
-define(MASK32, 16#FFFFFFFF).
-define(MASK64, 16#FFFFFFFFFFFFFFFF).
-define(is_uint(N, Bits), (is_integer(N) andalso N >= 0 andalso N < (1 bsl Bits))).
-define(is_sint(N, Bits), (is_integer(N) andalso N >= -(1 bsl (Bits - 1))
                           andalso N < (1 bsl (Bits - 1)))).

%%====================================================================
%% 错误
%%====================================================================

-doc "抛出解码错误。".
-spec decode_error(term(), map()) -> no_return().
decode_error(Reason, Context) ->
    erlang:error({protobuf_decode, Reason, Context}).

-doc "抛出编码错误。".
-spec encode_error(term(), map()) -> no_return().
encode_error(Reason, Context) ->
    erlang:error({protobuf_encode, Reason, Context}).

%%====================================================================
%% varint
%%====================================================================

-doc """
编码无符号 varint。参数必须在 0..2^64-1。
负数先用 `to_uint64/1`（int32/int64 的符号扩展）或 `encode_zigzag/1` 转换。
""".
-spec encode_varint(non_neg_integer()) -> binary().
encode_varint(N) when is_integer(N), N >= 0, N < 128 ->
    <<N>>;
encode_varint(N) when ?is_uint(N, 64) ->
    ev(N, <<>>);
encode_varint(N) ->
    encode_error({out_of_range, varint, N}, #{}).

ev(N, Acc) when N < 128 ->
    <<Acc/binary, N>>;
ev(N, Acc) ->
    ev(N bsr 7, <<Acc/binary, 1:1, (N band 127):7>>).

-doc """
解码无符号 varint，返回 `{Value, Rest}`。

最多读 10 字节；第 10 字节超出 64 位的高位按 C++ 实现的做法丢弃。
超过 10 字节抛 `varint_too_long`，输入不完整抛 `truncated`。
""".
-spec decode_varint(binary()) -> {non_neg_integer(), binary()}.
decode_varint(<<0:1, A:7, R/binary>>) ->
    {A, R};
decode_varint(<<1:1, A:7, 0:1, B:7, R/binary>>) ->
    {(B bsl 7) bor A, R};
decode_varint(<<1:1, A:7, 1:1, B:7, 0:1, C:7, R/binary>>) ->
    {(C bsl 14) bor (B bsl 7) bor A, R};
decode_varint(Bin) when is_binary(Bin) ->
    dv(Bin, 0, 0, 0).

dv(_Bin, _Shift, _Acc, 10) ->
    decode_error(varint_too_long, #{});
dv(<<0:1, X:7, R/binary>>, Shift, Acc, _N) ->
    {((X bsl Shift) bor Acc) band ?MASK64, R};
dv(<<1:1, X:7, R/binary>>, Shift, Acc, N) ->
    dv(R, Shift + 7, (X bsl Shift) bor Acc, N + 1);
dv(<<>>, _Shift, _Acc, _N) ->
    decode_error(truncated, #{what => varint}).

-doc "zigzag 编码：有符号 → 无符号（0→0、-1→1、1→2 ...）。".
-spec encode_zigzag(integer()) -> non_neg_integer().
encode_zigzag(N) when is_integer(N), N >= 0 -> N bsl 1;
encode_zigzag(N) when is_integer(N) -> ((-N) bsl 1) - 1.

-doc "zigzag 解码：无符号 → 有符号。".
-spec decode_zigzag(non_neg_integer()) -> integer().
decode_zigzag(N) when is_integer(N), N >= 0, N band 1 =:= 0 -> N bsr 1;
decode_zigzag(N) when is_integer(N), N >= 0 -> -((N + 1) bsr 1).

-doc "取低 32 位并按有符号解释（解码 int32 / enum 用）。".
-spec to_int32(integer()) -> integer().
to_int32(N) ->
    <<S:32/signed>> = <<(N band ?MASK32):32>>,
    S.

-doc "取低 64 位并按有符号解释（解码 int64 用）。".
-spec to_int64(integer()) -> integer().
to_int64(N) ->
    <<S:64/signed>> = <<(N band ?MASK64):64>>,
    S.

-doc "取低 32 位（无符号）。".
-spec to_uint32(integer()) -> non_neg_integer().
to_uint32(N) -> N band ?MASK32.

-doc "取低 64 位（无符号）；负数得到其 64 位补码（编码 int32 / int64 负数用）。".
-spec to_uint64(integer()) -> non_neg_integer().
to_uint64(N) -> N band ?MASK64.

%%====================================================================
%% tag
%%====================================================================

-doc "编码字段 tag。".
-spec encode_tag(field_number(), wire_type()) -> binary().
encode_tag(FieldNum, WireType)
  when is_integer(FieldNum), FieldNum >= 1, FieldNum =< ?MAX_FIELD_NUMBER ->
    encode_varint((FieldNum bsl 3) bor wire_type_code(WireType));
encode_tag(FieldNum, _WireType) ->
    encode_error({invalid_field_number, FieldNum}, #{}).

-doc """
解码字段 tag，返回 `{FieldNumber, WireType, Rest}`。
字段号为 0、tag 超过 32 位、wire type 为 6/7 都抛 `invalid_tag`。
""".
-spec decode_tag(binary()) -> {field_number(), wire_type(), binary()}.
decode_tag(Bin) ->
    {Key, Rest} = decode_varint(Bin),
    FieldNum = Key bsr 3,
    if
        FieldNum < 1; FieldNum > ?MAX_FIELD_NUMBER ->
            decode_error(invalid_tag, #{tag => Key});
        true ->
            {FieldNum, wire_type(Key band 7), Rest}
    end.

-doc "wire type 编号 → 原子；6、7 抛 `invalid_tag`。".
-spec wire_type(0..7) -> wire_type().
wire_type(0) -> varint;
wire_type(1) -> i64;
wire_type(2) -> len;
wire_type(3) -> sgroup;
wire_type(4) -> egroup;
wire_type(5) -> i32;
wire_type(N) -> decode_error(invalid_tag, #{wire_type => N}).

-doc "wire type 原子 → 编号。".
-spec wire_type_code(wire_type()) -> 0..5.
wire_type_code(varint) -> 0;
wire_type_code(i64) -> 1;
wire_type_code(len) -> 2;
wire_type_code(sgroup) -> 3;
wire_type_code(egroup) -> 4;
wire_type_code(i32) -> 5.

%%====================================================================
%% 长度前缀
%%====================================================================

-doc "长度前缀：`[varint(size), Data]`。".
-spec encode_len(iodata()) -> iodata().
encode_len(Data) when is_binary(Data) ->
    [encode_varint(byte_size(Data)), Data];
encode_len(Data) ->
    [encode_varint(iolist_size(Data)), Data].

-doc "读长度前缀的字节串，返回 `{Bytes, Rest}`；Bytes 是子二进制。".
-spec decode_len(binary()) -> {binary(), binary()}.
decode_len(Bin) ->
    {Len, R} = decode_varint(Bin),
    case R of
        <<Bytes:Len/binary, Rest/binary>> -> {Bytes, Rest};
        _ -> decode_error(truncated, #{what => len, need => Len, have => byte_size(R)})
    end.

%%====================================================================
%% 浮点
%%====================================================================

-doc "编码 float（32 位，小端）。超出 float 范围的有限值按 C++ 的做法变成 ±inf。".
-spec encode_float(float_value() | integer()) -> binary().
encode_float(infinity) -> <<16#7F800000:32/little>>;
encode_float('-infinity') -> <<16#FF800000:32/little>>;
encode_float(nan) -> <<16#7FC00000:32/little>>;
encode_float(N) when is_integer(N) -> encode_float(float(N));
encode_float(F) when is_float(F) ->
    try <<F:32/float-little>>
    catch error:badarg when F > 0 -> encode_float(infinity);
          error:badarg -> encode_float('-infinity')
    end;
encode_float(V) ->
    encode_error({bad_value, float, V}, #{}).

-doc "解码 float，返回 `{Value, Rest}`；inf / nan 用原子表示。".
-spec decode_float(binary()) -> {float_value(), binary()}.
decode_float(<<Bits:32/little, Rest/binary>>) ->
    {float32(Bits), Rest};
decode_float(_) ->
    decode_error(truncated, #{what => fixed32}).

float32(Bits) ->
    case Bits band 16#7F800000 of
        16#7F800000 when Bits band 16#007FFFFF =/= 0 -> nan;
        16#7F800000 when Bits band 16#80000000 =:= 0 -> infinity;
        16#7F800000 -> '-infinity';
        _ -> <<F:32/float>> = <<Bits:32>>, F
    end.

-doc "编码 double（64 位，小端）。".
-spec encode_double(float_value() | integer()) -> binary().
encode_double(infinity) -> <<16#7FF0000000000000:64/little>>;
encode_double('-infinity') -> <<16#FFF0000000000000:64/little>>;
encode_double(nan) -> <<16#7FF8000000000000:64/little>>;
encode_double(N) when is_integer(N) ->
    try float(N) of F -> <<F:64/float-little>>
    catch error:badarg when N > 0 -> encode_double(infinity);
          error:badarg -> encode_double('-infinity')
    end;
encode_double(F) when is_float(F) -> <<F:64/float-little>>;
encode_double(V) ->
    encode_error({bad_value, double, V}, #{}).

-doc "解码 double，返回 `{Value, Rest}`。".
-spec decode_double(binary()) -> {float_value(), binary()}.
decode_double(<<Bits:64/little, Rest/binary>>) ->
    {float64(Bits), Rest};
decode_double(_) ->
    decode_error(truncated, #{what => fixed64}).

float64(Bits) ->
    case Bits band 16#7FF0000000000000 of
        16#7FF0000000000000 when Bits band 16#000FFFFFFFFFFFFF =/= 0 -> nan;
        16#7FF0000000000000 when Bits band 16#8000000000000000 =:= 0 -> infinity;
        16#7FF0000000000000 -> '-infinity';
        _ -> <<F:64/float>> = <<Bits:64>>, F
    end.

%%====================================================================
%% 标量
%%====================================================================

-doc "标量类型对应的 wire type。".
-spec scalar_wire_type(scalar_type()) -> wire_type().
scalar_wire_type(T) when T =:= int32; T =:= int64; T =:= uint32; T =:= uint64;
                         T =:= sint32; T =:= sint64; T =:= bool; T =:= enum ->
    varint;
scalar_wire_type(T) when T =:= fixed64; T =:= sfixed64; T =:= double -> i64;
scalar_wire_type(T) when T =:= fixed32; T =:= sfixed32; T =:= float -> i32;
scalar_wire_type(T) when T =:= string; T =:= bytes -> len.

-doc """
编码一个标量值（不含 tag）。string / bytes 带长度前缀。
enum 只接受整数（符号到整数的转换在生成代码里做）。
""".
-spec encode_scalar(scalar_type(), term()) -> iodata().
encode_scalar(int32, V) when ?is_sint(V, 32) -> encode_varint(to_uint64(V));
encode_scalar(enum, V) when ?is_sint(V, 32) -> encode_varint(to_uint64(V));
encode_scalar(int64, V) when ?is_sint(V, 64) -> encode_varint(to_uint64(V));
encode_scalar(uint32, V) when ?is_uint(V, 32) -> encode_varint(V);
encode_scalar(uint64, V) when ?is_uint(V, 64) -> encode_varint(V);
encode_scalar(sint32, V) when ?is_sint(V, 32) -> encode_varint(encode_zigzag(V));
encode_scalar(sint64, V) when ?is_sint(V, 64) -> encode_varint(encode_zigzag(V));
encode_scalar(bool, true) -> <<1>>;
encode_scalar(bool, false) -> <<0>>;
encode_scalar(fixed32, V) when ?is_uint(V, 32) -> <<V:32/little>>;
encode_scalar(sfixed32, V) when ?is_sint(V, 32) -> <<V:32/little-signed>>;
encode_scalar(fixed64, V) when ?is_uint(V, 64) -> <<V:64/little>>;
encode_scalar(sfixed64, V) when ?is_sint(V, 64) -> <<V:64/little-signed>>;
encode_scalar(float, V) -> encode_float(V);
encode_scalar(double, V) -> encode_double(V);
encode_scalar(string, V) when is_binary(V) -> encode_len(V);
encode_scalar(bytes, V) when is_binary(V) -> encode_len(V);
encode_scalar(Type, V) ->
    encode_error({bad_value, Type, V}, #{}).

-doc """
解码一个标量值（tag 已读掉），返回 `{Value, Rest}`。
string 不在这里做 UTF-8 校验（是否校验由 `utf8_validation` 特性决定，见 `bpb_utf8`）。
""".
-spec decode_scalar(scalar_type(), binary()) -> {term(), binary()}.
decode_scalar(int32, B) -> {V, R} = decode_varint(B), {to_int32(V), R};
decode_scalar(enum, B) -> {V, R} = decode_varint(B), {to_int32(V), R};
decode_scalar(int64, B) -> {V, R} = decode_varint(B), {to_int64(V), R};
decode_scalar(uint32, B) -> {V, R} = decode_varint(B), {to_uint32(V), R};
decode_scalar(uint64, B) -> decode_varint(B);
decode_scalar(sint32, B) ->
    {V, R} = decode_varint(B), {decode_zigzag(to_uint32(V)), R};
decode_scalar(sint64, B) -> {V, R} = decode_varint(B), {decode_zigzag(V), R};
decode_scalar(bool, B) -> {V, R} = decode_varint(B), {V =/= 0, R};
decode_scalar(fixed32, <<V:32/little, R/binary>>) -> {V, R};
decode_scalar(sfixed32, <<V:32/little-signed, R/binary>>) -> {V, R};
decode_scalar(fixed64, <<V:64/little, R/binary>>) -> {V, R};
decode_scalar(sfixed64, <<V:64/little-signed, R/binary>>) -> {V, R};
decode_scalar(float, B) -> decode_float(B);
decode_scalar(double, B) -> decode_double(B);
decode_scalar(string, B) -> decode_len(B);
decode_scalar(bytes, B) -> decode_len(B);
decode_scalar(Type, _B) when Type =:= fixed32; Type =:= sfixed32 ->
    decode_error(truncated, #{what => fixed32});
decode_scalar(Type, _B) when Type =:= fixed64; Type =:= sfixed64 ->
    decode_error(truncated, #{what => fixed64}).

%%====================================================================
%% packed
%%====================================================================

-doc "该标量类型能否 packed（数值类型可以，string / bytes 不行）。".
-spec packable(scalar_type()) -> boolean().
packable(string) -> false;
packable(bytes) -> false;
packable(_) -> true.

-doc "编码 packed 内容（不含 tag 与外层长度前缀）。".
-spec encode_packed(scalar_type(), [term()]) -> iodata().
encode_packed(Type, Values) ->
    case packable(Type) of
        true -> [encode_scalar(Type, V) || V <- Values];
        false -> encode_error({not_packable, Type}, #{})
    end.

-doc "解码 packed 内容（外层长度前缀已剥掉），返回值列表。".
-spec decode_packed(scalar_type(), binary()) -> [term()].
decode_packed(fixed32, B) -> [V || <<V:32/little>> <= exact(B, 4)];
decode_packed(sfixed32, B) -> [V || <<V:32/little-signed>> <= exact(B, 4)];
decode_packed(fixed64, B) -> [V || <<V:64/little>> <= exact(B, 8)];
decode_packed(sfixed64, B) -> [V || <<V:64/little-signed>> <= exact(B, 8)];
decode_packed(float, B) -> [float32(V) || <<V:32/little>> <= exact(B, 4)];
decode_packed(double, B) -> [float64(V) || <<V:64/little>> <= exact(B, 8)];
decode_packed(Type, B) ->
    case packable(Type) of
        true -> dp(Type, B, []);
        false -> decode_error({not_packable, Type}, #{})
    end.

exact(B, N) when byte_size(B) rem N =:= 0 -> B;
exact(B, N) -> decode_error(truncated, #{what => packed, size => byte_size(B), unit => N}).

dp(_Type, <<>>, Acc) ->
    lists:reverse(Acc);
dp(Type, B, Acc) ->
    {V, R} = decode_scalar(Type, B),
    dp(Type, R, [V | Acc]).

%%====================================================================
%% 字段整体
%%====================================================================

-doc """
从输入切出一个完整字段（含 tag），返回 `{FieldNumber, WireType, FieldBytes, Rest}`。
FieldBytes 可以原样拼进未知字段。group 会一直读到配对的 END_GROUP。
""".
-spec split_field(binary()) -> {field_number(), wire_type(), binary(), binary()}.
split_field(Bin) ->
    split_field(Bin, ?DEFAULT_MAX_DEPTH).

-doc "同 `split_field/1`，指定 group 嵌套深度上限。".
-spec split_field(binary(), non_neg_integer()) ->
    {field_number(), wire_type(), binary(), binary()}.
split_field(Bin, MaxDepth) ->
    {FieldNum, WireType, AfterTag} = decode_tag(Bin),
    case WireType of
        egroup -> decode_error(unexpected_end_group, #{field => FieldNum});
        _ -> ok
    end,
    Rest = skip_field(WireType, FieldNum, AfterTag, MaxDepth),
    Used = byte_size(Bin) - byte_size(Rest),
    <<FieldBytes:Used/binary, _/binary>> = Bin,
    {FieldNum, WireType, FieldBytes, Rest}.

-doc "跳过一个字段的值（tag 已读掉），返回剩余输入。".
-spec skip_field(wire_type(), field_number(), binary()) -> binary().
skip_field(WireType, FieldNum, Bin) ->
    skip_field(WireType, FieldNum, Bin, ?DEFAULT_MAX_DEPTH).

-doc "同 `skip_field/3`，指定 group 嵌套深度上限。".
-spec skip_field(wire_type(), field_number(), binary(), non_neg_integer()) -> binary().
skip_field(varint, _F, Bin, _D) ->
    {_, R} = decode_varint(Bin), R;
skip_field(i64, _F, <<_:64, R/binary>>, _D) -> R;
skip_field(i64, _F, _Bin, _D) -> decode_error(truncated, #{what => fixed64});
skip_field(i32, _F, <<_:32, R/binary>>, _D) -> R;
skip_field(i32, _F, _Bin, _D) -> decode_error(truncated, #{what => fixed32});
skip_field(len, _F, Bin, _D) ->
    {_, R} = decode_len(Bin), R;
skip_field(sgroup, F, _Bin, 0) ->
    decode_error(max_depth, #{field => F});
skip_field(sgroup, F, Bin, D) ->
    skip_group(F, Bin, D - 1);
skip_field(egroup, F, _Bin, _D) ->
    decode_error(unexpected_end_group, #{field => F}).

skip_group(F, Bin, D) ->
    case Bin of
        <<>> -> decode_error(truncated, #{what => group, field => F});
        _ -> ok
    end,
    case decode_tag(Bin) of
        {F, egroup, R} ->
            R;
        {Other, egroup, _R} ->
            decode_error(mismatched_end_group, #{field => F, got => Other});
        {F2, WT, R} ->
            skip_group(F, skip_field(WT, F2, R, D), D)
    end.
