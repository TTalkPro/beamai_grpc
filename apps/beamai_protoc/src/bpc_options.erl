-module(bpc_options).
-moduledoc """
选项解释（M3-04）：把 IR 里的 `options => {pending, OptionsMessage, Scope, [AstOption]}`
换成 descriptor.proto 形状的 map。

做法照 protoc 的 OptionInterpreter：

1. 每条选项先解析名字：第一段是普通名就在 `*Options` 消息里找字段，是 `(ext)` 就按
   作用域查扩展；后续各段逐层进入子消息。
2. 把值编码成一个线上字段（中间层用 length-delimited / group 包起来），按源码顺序追加。
3. 全部追加完后，把这串字节当作 `*Options` 消息按 descriptor.proto 的定义解码：
   认识的字段解成 map 的键（重复的子消息合并），扩展字段留在 `'$unknowns'` 里，
   形状与 gpb（maps + preserve_unknown_fields）解码 protoc 输出的结果相同。

聚合值（`{ ... }` text format）按目标消息的定义序列化：字段按编号排序，
repeated 标量按 packed 规则编码；支持扩展名 `[pkg.ext]` 与 Any 展开
`[type.googleapis.com/pkg.Msg] { ... }`；`message_set_wire_format` 消息里的扩展按
MessageSet 的 Item group 编码。

与 protoc 输出逐字节对齐的一个细节：protoc 二进制里编进了几份带扩展的 .proto
（`?PROTOC_BUILTIN` 列出），这些扩展在 protoc 重新解析选项时会被认出来——
同一扩展多次赋值会合并成一个规范编码的值，并按字段号排在真正未知的扩展之前。
这里照样处理，保证 descriptor 与 protoc 的完全相同。
""".

-export([interpret/4, index/1, index_file/2, empty_index/0, decode_message/3]).

-export_type([index/0]).

-type index() :: #{msgs := #{binary() => map()}, enums := #{binary() => map()},
                   exts := #{binary() => map()}, ext_by_num := #{{binary(), integer()} => map()}}.

-record(cx, {file :: binary(),
             index :: index(),
             symtab :: {bpc_symbols:table(), bpc_symbols:scope()} | undefined,
             diags = [] :: [bpc_diag:diag()],
             used = [] :: [binary()]}).

-define(ANY, <<"google.protobuf.Any">>).

%% protoc 36.2 二进制内嵌（因而能识别其中扩展）的 .proto
-define(PROTOC_BUILTIN, [<<"google/protobuf/cpp_features.proto">>,
                         <<"google/protobuf/cpp_file_options.proto">>,
                         <<"google/protobuf/internal_options.proto">>,
                         <<"google/protobuf/java_features.proto">>,
                         <<"google/protobuf/compiler/java/java_features.proto">>,
                         <<"google/protobuf/compiler/csharp/c_sharp_features.proto">>,
                         <<"google/protobuf/json_enumvalue_options.proto">>]).

%%====================================================================
%% 入口
%%====================================================================

-doc """
解释一个文件 IR 里全部待定选项。`Index` 由 `index/1` 从全部文件的 IR 建立。
返回 `{Ir, Diags, Used}`，Used 是选项名解析时命中过符号的文件。
""".
-spec interpret(map(), index(), bpc_symbols:table(), bpc_symbols:scope()) ->
    {map(), [bpc_diag:diag()], [binary()]}.
interpret(#{name := File} = Ir, Index, Table, Scope) ->
    Cx0 = #cx{file = File, index = Index, symtab = {Table, Scope}},
    {Ir2, Cx1} = walk(Ir, Cx0),
    {Ir2, lists:reverse(Cx1#cx.diags), lists:usort(Cx1#cx.used)}.

%% 遍历 IR，替换所有待定选项
walk(M, Cx0) when is_map(M) ->
    {M1, Cx1} = case M of
                    #{options := {pending, OptMsg, Scope, Opts}} ->
                        case options(OptMsg, Scope, Opts, Cx0) of
                            {none, C} -> {maps:remove(options, M), C};
                            {Map, C} -> {M#{options := Map}, C}
                        end;
                    #{options := {pending_empty, OptMsg}} ->
                        {M#{options := decode(atom_to_binary(OptMsg), <<>>, Cx0)}, Cx0};
                    #{options := #{map_entry := true}} ->
                        Bytes = [bpb_wire:encode_tag(7, varint), <<1>>],
                        {M#{options := decode(<<"google.protobuf.MessageOptions">>,
                                              iolist_to_binary(Bytes), Cx0)}, Cx0};
                    _ -> {M, Cx0}
                end,
    maps:fold(fun(K, V, {Acc, C}) when is_list(V) ->
                      {V2, C2} = walk_list(V, C),
                      {Acc#{K := V2}, C2};
                 (_K, _V, AccC) -> AccC
              end, {M1, Cx1}, M1);
walk(X, Cx) ->
    {X, Cx}.

walk_list(L, Cx) ->
    {Rev, Cx2} = lists:foldl(fun(X, {Acc, C}) -> {Y, C2} = walk(X, C), {[Y | Acc], C2} end,
                             {[], Cx}, L),
    {lists:reverse(Rev), Cx2}.

options(_OptMsg, _Scope, [], Cx) ->
    {none, Cx};
options(OptMsg0, Scope, Opts, Cx0) ->
    OptMsg = atom_to_binary(OptMsg0),
    %% 文件选项以 "包.dummy" 作查找起点（protoc AllocateOptions）
    RelTo = case OptMsg of
                <<"google.protobuf.FileOptions">> -> join(Scope, <<"dummy">>);
                _ -> Scope
            end,
    {Entries, Cx1} = lists:foldl(fun(O, {Acc, C}) -> single(O, OptMsg, RelTo, Acc, C) end,
                                 {[], Cx0}, Opts),
    {decode(OptMsg, iolist_to_binary(lists:reverse(Entries)), Cx1), Cx1}.

%%====================================================================
%% 一条选项
%%====================================================================

single(#{name := Name, value := Value, pos := Pos0} = Opt, OptMsg, RelTo, Acc, Cx) ->
    NamePos = maps:get(name_pos, Opt, Pos0),
    ValuePos = maps:get(value_pos, Opt, Pos0),
    try
        {Inter, Leaf, Touched} = resolve_name(Name, OptMsg, RelTo, Cx),
        Debug = debug_name(Name),
        check_not_set(Inter, Leaf, Debug, Acc),
        {LeafBytes, ValueFiles} = value_errors(fun() -> encode_option_value(Leaf, Value, Debug, Cx) end),
        Bytes = lists:foldl(fun wrap/2, LeafBytes, lists:reverse(Inter)),
        {[iolist_to_binary(Bytes) | Acc], Cx#cx{used = Touched ++ ValueFiles ++ Cx#cx.used}}
    catch
        %% protoc：名字的错误报在选项名上（OPTION_NAME），值的错误报在值上（OPTION_VALUE）
        throw:{opt_error, name, Msg} -> {Acc, add_err(Cx, NamePos, Msg)};
        throw:{opt_error, value, Msg} -> {Acc, add_err(Cx, ValuePos, Msg)}
    end.

debug_name(Parts) ->
    iolist_to_binary(lists:join(".", [case P of
                                          {simple, B} -> B;
                                          {ext, B} -> [$(, B, $)]
                                      end || P <- Parts])).

%% 返回 {中间字段列表, 叶子字段}
resolve_name([{simple, <<"uninterpreted_option">>} | _], _OptMsg, _RelTo, _Cx) ->
    opt_error("Option must not use reserved name \"uninterpreted_option\".");
resolve_name([First | _] = Parts, OptMsg, RelTo, Cx) ->
    resolve_parts(Parts, First, OptMsg, RelTo, Cx, [], [], []).

resolve_parts([Part | Rest], First, Msg, RelTo, Cx, Seen, Inter, Touched0) ->
    Debug = debug_name(lists:reverse([Part | Seen])),
    {Lookup, Touched1} = case Part of
                             {ext, N0} -> bpc_symbols:lookup_t(N0, RelTo, options, Cx#cx.symtab);
                             _ -> {none, []}
                         end,
    Touched = Touched1 ++ Touched0,
    Field = case Part of
                {simple, N} ->
                    case find_field_by_name(Msg, N, Cx) of
                        {ok, F} -> F;
                        error -> unknown_option(Debug, undefined)
                    end;
                {ext, _} ->
                    case Lookup of
                        {ok, Full, #{kind := extension}} ->
                            ext_info(Full, Cx);
                        {ok, _, #{kind := field}} ->
                            %% 普通字段：protoc 也能找到，但它不属于这个消息
                            not_member(Debug, Msg);
                        {ok, _, _} ->
                            unknown_option(Debug, undefined);
                        {error, Why} ->
                            unknown_option(Debug, Why)
                    end
            end,
    case maps:get(containing, Field) of
        Msg -> ok;
        _ -> not_member(Debug, Msg)
    end,
    %% protoc：features 及其扩展不能在定义它们的同一个文件里使用
    case First =:= {simple, <<"features">>} andalso maps:get(file, Field) =:= Cx#cx.file of
        true -> opt_error(["Feature \"", Debug, "\" can't be used in the same file it's defined in."]);
        false -> ok
    end,
    case Rest of
        [] ->
            {lists:reverse(Inter), Field, Touched};
        _ ->
            case maps:get(kind, Field) of
                K when K =:= message; K =:= group ->
                    case maps:get(repeated, Field) of
                        true ->
                            opt_error(["Option field \"", Debug, "\" is a repeated message. "
                                       "Repeated message options must be initialized using an "
                                       "aggregate value."]);
                        false ->
                            resolve_parts(Rest, First, maps:get(type_name, Field), RelTo, Cx,
                                          [Part | Seen], [Field | Inter], Touched)
                    end;
                _ ->
                    opt_error(["Option \"", Debug, "\" is an atomic type, not a message."])
            end
    end.

-spec not_member(iodata(), binary()) -> no_return().
not_member(Debug, Msg) ->
    opt_error(["Option field \"", Debug, "\" is not a field or extension of message \"",
               short(Msg), "\"."]).

-spec unknown_option(iodata(), undefined | iodata()) -> no_return().
unknown_option(Debug, undefined) ->
    opt_error(["Option \"", Debug, "\" unknown. Ensure that your proto definition file "
               "imports the proto which defines the option (i.e. via import option after "
               "edition 2024)."]);
unknown_option(Debug, Why) ->
    case iolist_to_binary(Why) of
        <<"\"", _/binary>> = W ->
            case binary:match(W, <<"is resolved to">>) of
                nomatch -> unknown_option(Debug, undefined);
                _ -> opt_error(["Option \"", Debug, "\" ", W])
            end
    end.

%% protoc ExamineIfOptionIsSet：非 repeated 叶子已经设过就报错
check_not_set(_Inter, #{repeated := true}, _Debug, _Acc) ->
    ok;
check_not_set(Inter, Leaf, Debug, Acc) ->
    Fields = lists:append([fields_of(B) || B <- lists:reverse(Acc)]),
    case is_set(Inter, maps:get(number, Leaf), Fields) of
        true -> opt_error(["Option \"", Debug, "\" was already set."]);
        false -> ok
    end.

is_set([], Num, Fields) ->
    lists:keymember(Num, 1, Fields);
is_set([#{number := N, kind := K} | Rest], Num, Fields) ->
    lists:any(fun({FN, WT, Payload}) when FN =:= N ->
                      case {K, WT} of
                          {message, len} -> is_set(Rest, Num, safe_fields(Payload));
                          {group, sgroup} -> is_set(Rest, Num, safe_fields(Payload));
                          _ -> false
                      end;
                 (_) -> false
              end, Fields).

%% 切成 [{Num, WireType, Payload}]；len 的 Payload 去掉长度前缀，group 去掉首尾 tag
fields_of(<<>>) -> [];
fields_of(Bin) ->
    {Num, WT, FieldBytes, Rest} = bpb_wire:split_field(Bin),
    {_, _, AfterTag} = bpb_wire:decode_tag(FieldBytes),
    Payload = case WT of
                  len -> {P, _} = bpb_wire:decode_len(AfterTag), P;
                  sgroup ->
                      EndTag = bpb_wire:encode_tag(Num, egroup),
                      binary:part(AfterTag, 0, byte_size(AfterTag) - byte_size(EndTag));
                  _ -> AfterTag
              end,
    [{Num, WT, Payload} | fields_of(Rest)].

safe_fields(B) ->
    try fields_of(B) catch error:_ -> [] end.

wrap(#{number := N, kind := message}, Inner) ->
    [bpb_wire:encode_tag(N, len), bpb_wire:encode_len(Inner)];
wrap(#{number := N, kind := group}, Inner) ->
    [bpb_wire:encode_tag(N, sgroup), Inner, bpb_wire:encode_tag(N, egroup)].

%%====================================================================
%% 选项值（非聚合）——照 protoc SetOptionValue
%%====================================================================

%% 返回 {字段字节, 值里用到的扩展 / 类型所在文件}
encode_option_value(#{kind := K} = F, {aggregate, Fields}, _Debug, Cx)
  when K =:= message; K =:= group ->
    case encode_message(maps:get(type_name, F), Fields, Cx) of
        {ok, Bytes, Files} -> {field_bytes(F, Bytes), Files};
        {error, Msg} ->
            opt_error(["Error while parsing option value for \"", maps:get(name, F), "\": ", Msg])
    end;
encode_option_value(#{kind := K} = F, _Value, _Debug, _Cx) when K =:= message; K =:= group ->
    N = maps:get(name, F),
    opt_error(["Option \"", maps:get(full_name, F), "\" is a message. To set the entire message, "
               "use syntax like \"", N, " = { <proto text format> }\". To set fields within it, "
               "use syntax like \"", N, ".foo = value\"."]);
encode_option_value(F, Value, _Debug, Cx) ->
    V = option_scalar(F, Value, Cx),
    {scalar_field(F, V), []}.

option_scalar(#{kind := {scalar, T}} = F, Value, _Cx) ->
    Full = maps:get(full_name, F),
    case int_class(T) of
        {signed, Bits} ->
            Name = int_name(T),
            case Value of
                {int, I} ->
                    Min = -(1 bsl (Bits - 1)), Max = (1 bsl (Bits - 1)) - 1,
                    case I >= Min andalso I =< Max of
                        true -> I;
                        false -> opt_error(out_of_range(Name, Min, Max, Full))
                    end;
                _ -> opt_error(must_be_int(Name, -(1 bsl (Bits - 1)), (1 bsl (Bits - 1)) - 1, Full))
            end;
        {unsigned, Bits} ->
            Name = int_name(T), Max = (1 bsl Bits) - 1,
            case Value of
                {int, I} when I >= 0, I =< Max -> I;
                {int, I} when I > Max -> opt_error(out_of_range(Name, 0, Max, Full));
                _ -> opt_error(must_be_int(Name, 0, Max, Full))
            end;
        float ->
            case Value of
                {int, I} -> float_or_inf(I);
                {float, X} -> X;
                {ident, <<"inf">>} -> infinity;
                {ident, <<"nan">>} -> nan;
                {neg_ident, <<"inf">>} -> '-infinity';
                {neg_ident, <<"nan">>} -> nan;
                _ -> opt_error(["Value must be number for ", atom_to_list(T), " option \"",
                                Full, "\"."])
            end;
        bool ->
            case Value of
                {ident, <<"true">>} -> true;
                {ident, <<"false">>} -> false;
                {ident, _} -> opt_error(["Value must be \"true\" or \"false\" for boolean option \"",
                                         Full, "\"."]);
                _ -> opt_error(["Value must be identifier for boolean option \"", Full, "\"."])
            end;
        string ->
            case Value of
                {string, S} -> S;
                _ -> opt_error(["Value must be quoted string for string option \"", Full, "\"."])
            end
    end;
option_scalar(#{kind := enum, type_name := EnumName} = F, Value, Cx) ->
    Full = maps:get(full_name, F),
    case Value of
        {ident, V} ->
            Enum = maps:get(EnumName, maps:get(enums, Cx#cx.index)),
            case maps:find(V, maps:get(by_name, Enum)) of
                {ok, Num} -> Num;
                error ->
                    Sibling = sibling_enum_value(EnumName, V, Cx),
                    opt_error(["Enum type \"", EnumName, "\" has no value named \"", V,
                               "\" for option \"", Full, "\"",
                               case Sibling of
                                   true -> ". This appears to be a value from a sibling type.";
                                   false -> "."
                               end])
            end;
        _ -> opt_error(["Value must be identifier for enum-valued option \"", Full, "\"."])
    end.

%% 值名在枚举的外层作用域里，但属于别的枚举
sibling_enum_value(EnumName, V, Cx) ->
    {Table, _} = Cx#cx.symtab,
    Scope = parent(EnumName),
    case maps:get(join(Scope, V), Table, undefined) of
        #{kind := enum_value} -> true;
        _ -> false
    end.

out_of_range(Name, Min, Max, Full) ->
    io_lib:format("Value out of range, ~b to ~b, for ~s option \"~ts\".", [Min, Max, Name, Full]).

must_be_int(Name, Min, Max, Full) ->
    io_lib:format("Value must be integer, from ~b to ~b, for ~s option \"~ts\".",
                  [Min, Max, Name, Full]).

int_class(T) when T =:= int32; T =:= sint32; T =:= sfixed32 -> {signed, 32};
int_class(T) when T =:= int64; T =:= sint64; T =:= sfixed64 -> {signed, 64};
int_class(T) when T =:= uint32; T =:= fixed32 -> {unsigned, 32};
int_class(T) when T =:= uint64; T =:= fixed64 -> {unsigned, 64};
int_class(T) when T =:= float; T =:= double -> float;
int_class(bool) -> bool;
int_class(T) when T =:= string; T =:= bytes -> string.

int_name(T) ->
    case int_class(T) of
        {signed, 32} -> "int32";
        {signed, 64} -> "int64";
        {unsigned, 32} -> "uint32";
        {unsigned, 64} -> "uint64"
    end.

float_or_inf(I) ->
    try float(I) catch error:badarg when I > 0 -> infinity; error:badarg -> '-infinity' end.

%%====================================================================
%% 编码
%%====================================================================

scalar_field(#{number := N} = F, V) ->
    T = wire_scalar(F),
    [bpb_wire:encode_tag(N, bpb_wire:scalar_wire_type(T)), bpb_wire:encode_scalar(T, V)].

wire_scalar(#{kind := {scalar, T}}) -> T;
wire_scalar(#{kind := enum}) -> enum.

field_bytes(#{number := N, kind := message}, Bytes) ->
    [bpb_wire:encode_tag(N, len), bpb_wire:encode_len(Bytes)];
field_bytes(#{number := N, kind := group}, Bytes) ->
    [bpb_wire:encode_tag(N, sgroup), Bytes, bpb_wire:encode_tag(N, egroup)].

%% text format 消息 → 线上字节（字段按编号排序，同一字段内保持顺序）
encode_message(MsgName, TextFields, Cx) ->
    try
        Values = collect_text(MsgName, TextFields, Cx),
        {ok, iolist_to_binary(serialize(Values, Cx)), value_files(Values, Cx)}
    catch
        throw:{text_error, Msg} -> {error, Msg}
    end.

%% 聚合值里用到的扩展字段与消息类型所在的文件（import 是否用到）
value_files(Values, Cx) ->
    Msgs = maps:get(msgs, Cx#cx.index),
    lists:append(
      [[maps:get(file, F) || maps:get(is_ext, F, false)]
       ++ lists:append([[maps:get(file, maps:get(T, Msgs)) || maps:is_key(T, Msgs)]
                        ++ value_files(Sub, Cx) || {message, T, Sub} <- Vs])
       || {F, Vs} <- Values]).

%% 返回 [{FieldInfo, [Value]}]，按字段编号排序
collect_text(?ANY, [#{name := {any, Domain, Type}, value := V}], Cx) ->
    any_value(Domain, Type, V, Cx);
collect_text(MsgName, TextFields, Cx) ->
    Grouped = lists:foldl(
                fun(#{name := FName, value := V}, Acc) ->
                        F = text_field(MsgName, FName, Cx),
                        Num = maps:get(number, F),
                        Vals = case V of
                                   {list, L} ->
                                       require_repeated(F, ["Field \"", maps:get(name, F),
                                                            "\" is not repeated."]),
                                       L;
                                   _ -> [V]
                               end,
                        case lists:keyfind(Num, 1, Acc) of
                            false -> [{Num, F, Vals} | Acc];
                            {Num, F, Old} ->
                                require_repeated(F, ["Non-repeated field \"", maps:get(name, F),
                                                     "\" is specified multiple times."]),
                                lists:keyreplace(Num, 1, Acc, {Num, F, Old ++ Vals})
                        end
                end, [], TextFields),
    [{F, [text_value(F, V, Cx) || V <- Vals]} || {_, F, Vals} <- lists:keysort(1, Grouped)].

require_repeated(#{repeated := true}, _Msg) -> ok;
require_repeated(_F, Msg) -> text_error(Msg).

any_value(Domain, Type, V, Cx) when Domain =:= <<"type.googleapis.com">>;
                                     Domain =:= <<"type.googleprod.com">> ->
    case maps:find(Type, maps:get(msgs, Cx#cx.index)) of
        {ok, _} ->
            Inner = case V of
                        {message, Fs} -> Fs;
                        _ -> text_error(["Expected \"{\"."])
                    end,
            Bytes = case encode_message(Type, Inner, Cx) of
                        {ok, B, _} -> B;
                        {error, M} -> throw({text_error, M})
                    end,
            Url = <<Domain/binary, "/", Type/binary>>,
            Fields = maps:get(by_num, maps:get(?ANY, maps:get(msgs, Cx#cx.index))),
            [{maps:get(1, Fields), [Url]}, {maps:get(2, Fields), [Bytes]}];
        error ->
            text_error(["Could not find type \"", Domain, "/", Type,
                        "\" stored in google.protobuf.Any."])
    end;
any_value(Domain, Type, _V, _Cx) ->
    text_error(["Could not find type \"", Domain, "/", Type, "\" stored in google.protobuf.Any."]).

text_field(MsgName, {field, Name}, Cx) ->
    case find_field_by_name(MsgName, Name, Cx) of
        {ok, F} -> F;
        error ->
            %% group 字段在 text format 里用 group 的类型名（首字母大写）
            Lower = string:lowercase(Name),
            case find_field_by_name(MsgName, Lower, Cx) of
                {ok, #{kind := group, type_name := TN} = F} ->
                    case short(TN) of
                        Name -> F;
                        _ -> no_field(MsgName, Name)
                    end;
                _ -> no_field(MsgName, Name)
            end
    end;
text_field(MsgName, {ext, Name}, Cx) ->
    case bpc_symbols:lookup(Name, MsgName, all, Cx#cx.symtab) of
        {ok, Full, #{kind := extension}} ->
            F = ext_info(Full, Cx),
            case maps:get(containing, F) of
                MsgName -> F;
                _ -> text_error(["Extension \"", Name, "\" does not extend message type \"",
                                 MsgName, "\"."])
            end;
        {ok, Full, #{kind := message}} ->
            %% MessageSet 简写：[pkg.Element] 指 Element 里声明的、类型为 Element 的扩展
            case message_set(MsgName, Cx) andalso message_set_ext(MsgName, Full, Cx) of
                {ok, F} -> F;
                _ -> text_error(["Extension \"", Name, "\" is not defined or is not an "
                                 "extension of \"", MsgName, "\"."])
            end;
        _ ->
            text_error(["Extension \"", Name, "\" is not defined or is not an extension of \"",
                        MsgName, "\"."])
    end;
text_field(MsgName, {any, _, _}, _Cx) ->
    text_error(["Message type \"", MsgName, "\" is not google.protobuf.Any."]).

message_set(MsgName, Cx) ->
    case maps:find(MsgName, maps:get(msgs, Cx#cx.index)) of
        {ok, #{message_set := true}} -> true;
        _ -> false
    end.

message_set_ext(MsgName, ElemType, Cx) ->
    case [F || F <- maps:values(maps:get(exts, Cx#cx.index)),
               maps:get(containing, F) =:= MsgName, maps:get(type_name, F) =:= ElemType,
               maps:get(kind, F) =:= message, not maps:get(repeated, F),
               parent(maps:get(full_name, F)) =:= ElemType] of
        [F | _] -> {ok, F};
        [] -> error
    end.

-spec no_field(binary(), binary()) -> no_return().
no_field(MsgName, Name) ->
    text_error(["Message type \"", MsgName, "\" has no field named \"", Name, "\"."]).

text_value(#{kind := K} = F, {message, Fs}, Cx) when K =:= message; K =:= group ->
    {message, maps:get(type_name, F), collect_text(maps:get(type_name, F), Fs, Cx)};
text_value(#{kind := K} = F, _V, _Cx) when K =:= message; K =:= group ->
    text_error(["Expected \"{\", found value for message field \"", maps:get(name, F), "\"."]);
text_value(#{kind := enum, type_name := EnumName} = F, V, Cx) ->
    Enum = maps:get(EnumName, maps:get(enums, Cx#cx.index)),
    case V of
        {ident, Id} ->
            case maps:find(Id, maps:get(by_name, Enum)) of
                {ok, N} -> N;
                error -> text_error(["Unknown enumeration value of \"", Id, "\" for field \"",
                                     maps:get(name, F), "\"."])
            end;
        {int, I} ->
            case maps:get(closed, Enum) andalso not maps:is_key(I, maps:get(by_num, Enum)) of
                true -> text_error(["Unknown enumeration value of \"", integer_to_list(I),
                                    "\" for field \"", maps:get(name, F), "\"."]);
                false -> I
            end;
        _ -> text_error(["Expected integer or identifier, for field \"", maps:get(name, F), "\"."])
    end;
text_value(#{kind := {scalar, T}} = F, V, _Cx) ->
    Name = maps:get(name, F),
    case {int_class(T), V} of
        {{signed, Bits}, {int, I}} ->
            in_range(I, -(1 bsl (Bits - 1)), (1 bsl (Bits - 1)) - 1, Name);
        {{unsigned, Bits}, {int, I}} ->
            in_range(I, 0, (1 bsl Bits) - 1, Name);
        {{_, _}, _} ->
            text_error(["Expected integer, for field \"", Name, "\"."]);
        {float, {int, I}} -> float_or_inf(I);
        {float, {float, X}} -> X;
        {float, {ident, Id}} -> float_ident(Id, false, Name);
        {float, {neg_ident, Id}} -> float_ident(Id, true, Name);
        {float, _} -> text_error(["Expected double, for field \"", Name, "\"."]);
        {bool, {ident, B}} when B =:= <<"true">>; B =:= <<"True">>; B =:= <<"t">> -> true;
        {bool, {ident, B}} when B =:= <<"false">>; B =:= <<"False">>; B =:= <<"f">> -> false;
        {bool, {int, 1}} -> true;
        {bool, {int, 0}} -> false;
        {bool, _} -> text_error(["Invalid value for boolean field \"", Name, "\"."]);
        {string, {string, S}} -> S;
        {string, _} -> text_error(["Expected string, for field \"", Name, "\"."])
    end.

in_range(I, Min, Max, _Name) when I >= Min, I =< Max -> I;
in_range(I, _Min, _Max, Name) ->
    text_error(["Integer out of range (", integer_to_list(I), ") for field \"", Name, "\"."]).

float_ident(Id, Neg, Name) ->
    case string:lowercase(Id) of
        L when L =:= <<"inf">>; L =:= <<"infinity">> ->
            case Neg of true -> '-infinity'; false -> infinity end;
        <<"nan">> -> nan;
        _ -> text_error(["Expected double, got: ", Id, " for field \"", Name, "\"."])
    end.

serialize(Values, Cx) ->
    [serialize_field(F, Vs, Cx) || {F, Vs} <- Values].

serialize_field(#{repeated := true, packed := true, number := N} = F, Vs, _Cx) ->
    T = wire_scalar(F),
    [bpb_wire:encode_tag(N, len), bpb_wire:encode_len(bpb_wire:encode_packed(T, Vs))];
serialize_field(F, Vs, Cx) ->
    [serialize_value(F, V, Cx) || V <- Vs].

serialize_value(#{kind := message, is_ext := true, number := N, containing := C} = F,
                {message, _Type, Values}, Cx) ->
    Payload = iolist_to_binary(serialize(Values, Cx)),
    case message_set(C, Cx) of
        true ->
            %% MessageSet Item：group 1 { type_id(2) = 扩展号, message(3) = 内容 }
            [bpb_wire:encode_tag(1, sgroup),
             bpb_wire:encode_tag(2, varint), bpb_wire:encode_varint(N),
             bpb_wire:encode_tag(3, len), bpb_wire:encode_len(Payload),
             bpb_wire:encode_tag(1, egroup)];
        false ->
            field_bytes(F, Payload)
    end;
serialize_value(#{kind := K} = F, {message, _Type, Values}, Cx) when K =:= message; K =:= group ->
    field_bytes(F, iolist_to_binary(serialize(Values, Cx)));
serialize_value(F, V, _Cx) ->
    scalar_field(F, V).

%%====================================================================
%% 解码成 gpb 形状
%%====================================================================

decode(MsgName, Bin, Cx) ->
    Msg = maps:get(MsgName, maps:get(msgs, Cx#cx.index)),
    Empty = maps:from_list([{binary_to_atom(N), []}
                            || #{name := N, repeated := true} <- maps:values(maps:get(by_num, Msg))]),
    {Map, Unknowns0} = decode_fields(Bin, Msg, Cx, Empty, []),
    Unknowns = protoc_known_first(MsgName, lists:reverse(Unknowns0), Cx),
    case Unknowns of
        [] -> Map;
        _ -> Map#{'$unknowns' => [unknown(B) || B <- Unknowns]}
    end.

%% 内嵌在 protoc 里的扩展：合并、规范编码，按字段号排在前面（见 moduledoc）
protoc_known_first(MsgName, FieldBytesList, Cx) ->
    ByNum = maps:get(ext_by_num, Cx#cx.index),
    Known = fun(B) ->
                    {Num, _, _} = bpb_wire:decode_tag(B),
                    case maps:find({MsgName, Num}, ByNum) of
                        {ok, #{file := F} = Info} ->
                            case lists:member(F, ?PROTOC_BUILTIN) of
                                true -> {true, Info};
                                false -> false
                            end;
                        error -> false
                    end
            end,
    {KnownBs, Rest} = lists:partition(fun(B) -> Known(B) =/= false end, FieldBytesList),
    Groups = lists:foldl(fun(B, Acc) ->
                                 {true, #{number := N} = Info} = Known(B),
                                 maps:update_with(N, fun({I, L}) -> {I, L ++ [B]} end,
                                                  {Info, [B]}, Acc)
                         end, #{}, KnownBs),
    Canon = lists:append([canonical_field(Info, Bs, Cx)
                          || {_, {Info, Bs}} <- lists:keysort(1, maps:to_list(Groups))]),
    Canon ++ Rest.

%% 一个字段的全部出现 → 规范编码后的字段字节列表
canonical_field(#{repeated := true} = F, Bs, Cx) ->
    Values = lists:append([raw_values(F, B) || B <- Bs]),
    case F of
        #{packed := true} ->
            [iolist_to_binary(serialize_field(F, Values, Cx))];
        #{kind := K} when K =:= message; K =:= group ->
            [iolist_to_binary(field_bytes(F, canonical_message(maps:get(type_name, F), V, Cx)))
             || V <- Values];
        _ ->
            [iolist_to_binary(scalar_field(F, V)) || V <- Values]
    end;
canonical_field(#{kind := K} = F, Bs, Cx) when K =:= message; K =:= group ->
    Payload = iolist_to_binary([V || B <- Bs, V <- raw_values(F, B)]),
    [iolist_to_binary(field_bytes(F, canonical_message(maps:get(type_name, F), Payload, Cx)))];
canonical_field(F, Bs, _Cx) ->
    [iolist_to_binary(scalar_field(F, lists:last(raw_values(F, lists:last(Bs)))))].

%% 字段字节 → 原始值（标量为数值；消息为内容字节）
raw_values(#{kind := message}, B) ->
    {_, _, AfterTag} = bpb_wire:decode_tag(B),
    {P, _} = bpb_wire:decode_len(AfterTag),
    [P];
raw_values(#{kind := group, number := N}, B) ->
    {_, _, AfterTag} = bpb_wire:decode_tag(B),
    EndTag = bpb_wire:encode_tag(N, egroup),
    [binary:part(AfterTag, 0, byte_size(AfterTag) - byte_size(EndTag))];
raw_values(F, B) ->
    {_, WT, AfterTag} = bpb_wire:decode_tag(B),
    T = wire_scalar(F),
    case WT =:= len andalso bpb_wire:packable(T) of
        true -> {P, _} = bpb_wire:decode_len(AfterTag), bpb_wire:decode_packed(T, P);
        false -> {V, _} = bpb_wire:decode_scalar(T, AfterTag), [V]
    end.

%% 按定义规范化一条消息：已知字段按编号排序、合并，未知字段原样放最后
canonical_message(MsgName, Bin, Cx) ->
    case maps:find(MsgName, maps:get(msgs, Cx#cx.index)) of
        error -> Bin;
        {ok, #{by_num := ByNum}} ->
            {Known, Unknown} = split_known(Bin, ByNum, #{}, []),
            iolist_to_binary(
              [canonical_field(maps:get(N, ByNum), Bs, Cx)
               || {N, Bs} <- lists:keysort(1, maps:to_list(Known))] ++ lists:reverse(Unknown))
    end.

split_known(<<>>, _ByNum, Known, Unknown) ->
    {maps:map(fun(_, L) -> lists:reverse(L) end, Known), Unknown};
split_known(Bin, ByNum, Known, Unknown) ->
    {Num, _WT, FieldBytes, Rest} = bpb_wire:split_field(Bin),
    case maps:is_key(Num, ByNum) of
        true -> split_known(Rest, ByNum, maps:update_with(Num, fun(L) -> [FieldBytes | L] end,
                                                          [FieldBytes], Known), Unknown);
        false -> split_known(Rest, ByNum, Known, [FieldBytes | Unknown])
    end.

-doc """
按索引里的定义把线上字节解成 gpb 形状的 map（认识的字段成键，其余进 `'$unknowns'`）。
""".
-spec decode_message(binary(), binary(), index()) -> map().
decode_message(MsgName, Bin, Index) ->
    decode(MsgName, Bin, #cx{file = <<>>, index = Index, symtab = undefined}).

%% 已知字段：repeated 逐个追加；非 repeated 的子消息把各次出现的内容拼起来一次解码
%% （等价于 protobuf 的合并语义）；非 repeated 标量取最后一次。
decode_fields(Bin, Msg, Cx, Map0, Unk0) ->
    {Known, Unk} = split_fields(Bin, maps:get(by_num, Msg), [], Unk0),
    Grouped = lists:foldl(fun({F, B}, Acc) ->
                                  N = maps:get(number, F),
                                  case lists:keyfind(N, 1, Acc) of
                                      false -> [{N, F, [B]} | Acc];
                                      {N, F, Bs} -> lists:keyreplace(N, 1, Acc, {N, F, [B | Bs]})
                                  end
                          end, [], Known),
    Map = lists:foldl(fun({_, F, Bs}, M) -> put_field(F, lists:reverse(Bs), M, Cx) end,
                      Map0, Grouped),
    {Map, Unk}.

split_fields(<<>>, _ByNum, Known, Unk) ->
    {lists:reverse(Known), Unk};
split_fields(Bin, ByNum, Known, Unk) ->
    {Num, _WT, FieldBytes, Rest} = bpb_wire:split_field(Bin),
    case maps:find(Num, ByNum) of
        {ok, F} -> split_fields(Rest, ByNum, [{F, FieldBytes} | Known], Unk);
        error -> split_fields(Rest, ByNum, Known, [FieldBytes | Unk])
    end.

put_field(#{name := Name, repeated := true} = F, Bs, Map, Cx) ->
    Key = binary_to_atom(Name),
    Map#{Key => lists:append([field_values(F, B, Cx) || B <- Bs])};
put_field(#{name := Name, kind := K, type_name := T} = F, Bs, Map, Cx)
  when K =:= message; K =:= group ->
    Payload = iolist_to_binary([P || B <- Bs, P <- raw_values(F, B)]),
    Map#{binary_to_atom(Name) => decode(T, Payload, Cx)};
put_field(#{name := Name} = F, Bs, Map, Cx) ->
    Map#{binary_to_atom(Name) => lists:last(field_values(F, lists:last(Bs), Cx))}.

field_values(#{kind := K, type_name := T} = F, B, Cx) when K =:= message; K =:= group ->
    [decode(T, P, Cx) || P <- raw_values(F, B)];
field_values(F, B, Cx) ->
    [enum_name(F, V, Cx) || V <- raw_values(F, B)].

enum_name(#{kind := enum, type_name := E}, V, Cx) ->
    Enum = maps:get(E, maps:get(enums, Cx#cx.index)),
    case maps:find(V, maps:get(by_num, Enum)) of
        {ok, Name} -> binary_to_atom(Name);
        error -> V
    end;
enum_name(_, V, _Cx) ->
    V.

%% gpb 的未知字段形状
unknown(FieldBytes) ->
    {Num, WT, AfterTag} = bpb_wire:decode_tag(FieldBytes),
    case WT of
        varint -> {V, _} = bpb_wire:decode_varint(AfterTag), {varint, Num, V};
        i64 -> <<V:64/little, _/binary>> = AfterTag, {fixed64, Num, V};
        i32 -> <<V:32/little, _/binary>> = AfterTag, {fixed32, Num, V};
        len -> {V, _} = bpb_wire:decode_len(AfterTag), {length_delimited, Num, V};
        sgroup ->
            EndTag = bpb_wire:encode_tag(Num, egroup),
            Payload = binary:part(AfterTag, 0, byte_size(AfterTag) - byte_size(EndTag)),
            {group, Num, group_fields(Payload)}
    end.

group_fields(<<>>) -> [];
group_fields(Bin) ->
    {_, _, FieldBytes, Rest} = bpb_wire:split_field(Bin),
    [unknown(FieldBytes) | group_fields(Rest)].

%%====================================================================
%% 索引：从全部文件的 IR（选项尚未解释）建立消息 / 枚举 / 扩展表
%%====================================================================

-doc "从 `#{File => Ir}` 建立索引。".
-spec index(#{binary() => map()}) -> index().
index(Irs) ->
    maps:fold(fun(_File, Ir, Acc) -> index_file(Ir, Acc) end, empty_index(), Irs).

-doc "空索引。".
-spec empty_index() -> index().
empty_index() ->
    #{msgs => #{}, enums => #{}, exts => #{}, ext_by_num => #{}}.

-doc "把一个文件的 IR（选项尚未解释）加进索引。".
-spec index_file(map(), index()) -> index().
index_file(#{name := File} = Ir, Acc0) ->
    Pkg = maps:get(package, Ir, <<>>),
    Syntax = case Ir of
                 #{syntax := <<"proto3">>} -> proto3;
                 #{syntax := <<"editions">>} -> editions;
                 _ -> proto2
             end,
    Enc0 = case Syntax of
               editions -> feature_enc(file_opts(Ir), 'PACKED');
               _ -> undefined
           end,
    C = #{file => File, syntax => Syntax},
    Acc1 = lists:foldl(fun(M, A) -> index_msg(M, Pkg, Enc0, C, A) end, Acc0,
                       maps:get(message_type, Ir, [])),
    Acc2 = lists:foldl(fun(E, A) -> index_enum(E, Pkg, C, A) end, Acc1,
                       maps:get(enum_type, Ir, [])),
    lists:foldl(fun(X, A) -> index_ext(X, Pkg, Enc0, C, A) end, Acc2, maps:get(extension, Ir, [])).

index_msg(#{name := N} = M, Scope, Enc0, C, Acc0) ->
    Full = join(Scope, N),
    Enc = feature_enc(raw_opts(M), Enc0),
    Fields = [field_info(F, Full, Enc, C) || F <- maps:get(field, M, [])],
    MsgSet = [V || #{name := [{simple, <<"message_set_wire_format">>}], value := {ident, V}}
                       <- raw_opts(M)] =:= [<<"true">>],
    Entry = #{name => Full, message_set => MsgSet, file => maps:get(file, C),
              by_num => maps:from_list([{maps:get(number, F), F} || F <- Fields]),
              by_name => maps:from_list([{maps:get(name, F), F} || F <- Fields])},
    #{msgs := Msgs} = Acc0,
    Acc1 = Acc0#{msgs := Msgs#{Full => Entry}},
    Acc2 = lists:foldl(fun(Sub, A) -> index_msg(Sub, Full, Enc, C, A) end, Acc1,
                       maps:get(nested_type, M, [])),
    Acc3 = lists:foldl(fun(E, A) -> index_enum(E, Full, C, A) end, Acc2,
                       maps:get(enum_type, M, [])),
    lists:foldl(fun(X, A) -> index_ext(X, Full, Enc, C, A) end, Acc3, maps:get(extension, M, [])).

index_enum(#{name := N} = E, Scope, #{syntax := Syntax} = C0, #{enums := Enums} = Acc) ->
    Full = join(Scope, N),
    Values = maps:get(value, E, []),
    Closed = case Syntax of
                 proto2 -> true;
                 proto3 -> false;
                 editions -> feature_value(raw_opts(E), <<"enum_type">>) =:= <<"CLOSED">>
             end,
    Entry = #{name => Full, closed => Closed, file => maps:get(file, C0),
              by_name => maps:from_list([{VN, VNum} || #{name := VN, number := VNum} <- Values]),
              %% 同号取第一个（allow_alias）
              by_num => maps:from_list(lists:reverse([{VNum, VN} || #{name := VN, number := VNum}
                                                                      <- Values]))},
    Acc#{enums := Enums#{Full => Entry}}.

index_ext(#{name := N, extendee := <<$., Extendee/binary>>} = X, Scope, Enc, C,
          #{exts := Exts, ext_by_num := ByNum} = Acc) ->
    Full = join(Scope, N),
    Info = (field_info(X, Extendee, Enc, C))#{full_name => Full, is_ext => true},
    Acc#{exts := Exts#{Full => Info},
         ext_by_num := ByNum#{{Extendee, maps:get(number, Info)} => Info}};
index_ext(_, _Scope, _Enc, _C, Acc) ->
    Acc.

field_info(#{name := N, number := Num, label := L} = F, Containing, Enc, #{file := File, syntax := Syntax}) ->
    Kind = case maps:get(type, F, undefined) of
               'TYPE_MESSAGE' -> message;
               'TYPE_GROUP' -> group;
               'TYPE_ENUM' -> enum;
               undefined -> unresolved;
               T -> {scalar, scalar_atom(T)}
           end,
    TypeName = case maps:get(type_name, F, undefined) of
                   <<$., TN/binary>> -> TN;
                   Other -> Other
               end,
    Repeated = L =:= 'LABEL_REPEATED',
    %% editions 里 DELIMITED 编码的消息字段按 group 编码
    Kind2 = case Kind =:= message andalso Syntax =:= editions
                andalso feature_value(raw_opts(F), <<"message_encoding">>) =:= <<"DELIMITED">> of
                true -> group;
                false -> Kind
            end,
    #{name => N, number => Num, kind => Kind2, type_name => TypeName, repeated => Repeated,
      containing => Containing, file => File, full_name => join(Containing, N),
      packed => Repeated andalso packed(Kind2, F, Syntax, Enc)}.

packed(Kind, F, Syntax, Enc) ->
    Packable = case Kind of
                   {scalar, T} -> bpb_wire:packable(T);
                   enum -> true;
                   _ -> false
               end,
    Opts = raw_opts(F),
    Explicit = [V || #{name := [{simple, <<"packed">>}], value := {ident, V}} <- Opts],
    Packable andalso
        case {Explicit, Syntax} of
            {[<<"true">> | _], _} -> true;
            {[<<"false">> | _], _} -> false;
            {[], proto2} -> false;
            {[], proto3} -> true;
            {[], editions} -> feature_enc(Opts, Enc) =:= 'PACKED'
        end.

%% 选项尚未解释，从原始 AST 选项里读
raw_opts(#{options := {pending, _, _, Opts}}) -> Opts;
raw_opts(_) -> [].

file_opts(Ir) -> raw_opts(Ir).

feature_value(Opts, Feature) ->
    case [V || #{name := [{simple, <<"features">>}, {simple, F}], value := {ident, V}} <- Opts,
               F =:= Feature] of
        [] -> undefined;
        Vs -> lists:last(Vs)
    end.

feature_enc(Opts, Default) ->
    case feature_value(Opts, <<"repeated_field_encoding">>) of
        <<"PACKED">> -> 'PACKED';
        <<"EXPANDED">> -> 'EXPANDED';
        _ -> Default
    end.

scalar_atom(T) ->
    "TYPE_" ++ Rest = atom_to_list(T),
    list_to_atom(string:lowercase(Rest)).

ext_info(Full, Cx) ->
    case maps:find(Full, maps:get(exts, Cx#cx.index)) of
        {ok, F} -> F;
        error -> opt_error(["Option \"(", Full, ")\" unknown."])
    end.

find_field_by_name(MsgName, Name, Cx) ->
    case maps:find(MsgName, maps:get(msgs, Cx#cx.index)) of
        {ok, #{by_name := ByName}} -> maps:find(Name, ByName);
        error -> error
    end.

%%====================================================================

-spec opt_error(iodata()) -> no_return().
opt_error(Msg) -> throw({opt_error, name, Msg}).

%% 在 F 里抛出的选项错误都算值的错误
value_errors(F) ->
    try F()
    catch throw:{opt_error, name, Msg} -> throw({opt_error, value, Msg})
    end.
-spec text_error(iodata()) -> no_return().
text_error(Msg) -> throw({text_error, Msg}).

short(Full) -> lists:last(binary:split(Full, <<".">>, [global])).

parent(Full) ->
    case binary:matches(Full, <<".">>) of
        [] -> <<>>;
        Ms -> {P, _} = lists:last(Ms), binary:part(Full, 0, P)
    end.

join(<<>>, N) -> N;
join(S, N) -> <<S/binary, $., N/binary>>.

add_err(Cx, Pos, Msg) ->
    Cx#cx{diags = [bpc_diag:error(Cx#cx.file, Pos, Msg) | Cx#cx.diags]}.
