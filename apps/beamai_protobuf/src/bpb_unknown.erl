-module(bpb_unknown).
-moduledoc """
未知字段工具。

生成的代码把解码时不认识的字段原样（含 tag）拼接起来，放在消息 map 的
`'$unknown'` 键下，编码时原样写回。本模块提供对这段字节的读写。

字段值的表示：

| wire type | 值 |
|---|---|
| varint | `{varint, non_neg_integer()}` |
| i64 | `{i64, <<_:64>>}`（小端原始字节） |
| len | `{len, binary()}` |
| sgroup | `{group, binary()}`（group 内部的原始字节，不含起止 tag） |
| i32 | `{i32, <<_:32>>}` |
""".

-export([fields/1, get/2, delete/2, from_fields/1, encode_field/2]).

-export_type([value/0, field/0]).

-type value() :: {varint, non_neg_integer()}
               | {i64, <<_:64>>}
               | {len, binary()}
               | {group, binary()}
               | {i32, <<_:32>>}.
-type field() :: {bpb_wire:field_number(), value()}.

-doc "把未知字段字节解析成字段列表（保持原顺序）。".
-spec fields(binary()) -> [field()].
fields(Bin) ->
    fields(Bin, []).

fields(<<>>, Acc) ->
    lists:reverse(Acc);
fields(Bin, Acc) ->
    {F, WT, FieldBytes, Rest} = bpb_wire:split_field(Bin),
    fields(Rest, [{F, value(WT, F, FieldBytes)} | Acc]).

value(WT, F, FieldBytes) ->
    {F, WT, AfterTag} = bpb_wire:decode_tag(FieldBytes),
    case WT of
        varint -> {V, <<>>} = bpb_wire:decode_varint(AfterTag), {varint, V};
        i64 -> {i64, AfterTag};
        i32 -> {i32, AfterTag};
        len -> {Bytes, <<>>} = bpb_wire:decode_len(AfterTag), {len, Bytes};
        sgroup ->
            %% 去掉结尾的 END_GROUP tag
            EndTag = bpb_wire:encode_tag(F, egroup),
            Inner = byte_size(AfterTag) - byte_size(EndTag),
            <<Body:Inner/binary, EndTag/binary>> = AfterTag,
            {group, Body}
    end.

-doc "取某个字段号的全部值（按出现顺序）。".
-spec get(binary(), bpb_wire:field_number()) -> [value()].
get(Bin, FieldNum) ->
    [V || {F, V} <- fields(Bin), F =:= FieldNum].

-doc "删除某个字段号的全部出现，返回新的未知字段字节。".
-spec delete(binary(), bpb_wire:field_number()) -> binary().
delete(Bin, FieldNum) ->
    delete(Bin, FieldNum, []).

delete(<<>>, _FieldNum, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
delete(Bin, FieldNum, Acc) ->
    case bpb_wire:split_field(Bin) of
        {FieldNum, _WT, _Bytes, Rest} -> delete(Rest, FieldNum, Acc);
        {_F, _WT, Bytes, Rest} -> delete(Rest, FieldNum, [Bytes | Acc])
    end.

-doc "由字段列表构造未知字段字节。".
-spec from_fields([field()]) -> binary().
from_fields(Fields) ->
    iolist_to_binary([encode_field(F, V) || {F, V} <- Fields]).

-doc "编码单个未知字段（含 tag）。".
-spec encode_field(bpb_wire:field_number(), value()) -> iodata().
encode_field(F, {varint, V}) ->
    [bpb_wire:encode_tag(F, varint), bpb_wire:encode_varint(V)];
encode_field(F, {i64, <<_:64>> = B}) ->
    [bpb_wire:encode_tag(F, i64), B];
encode_field(F, {i32, <<_:32>> = B}) ->
    [bpb_wire:encode_tag(F, i32), B];
encode_field(F, {len, B}) when is_binary(B) ->
    [bpb_wire:encode_tag(F, len), bpb_wire:encode_len(B)];
encode_field(F, {group, B}) when is_binary(B) ->
    [bpb_wire:encode_tag(F, sgroup), B, bpb_wire:encode_tag(F, egroup)];
encode_field(F, V) ->
    bpb_wire:encode_error({bad_unknown_field, F, V}, #{}).
