-module(bpc_gen_descriptor).
-moduledoc """
IR → 序列化的 FileDescriptorProto。

- `encode/1`：完整编码（与 `protoc --descriptor_set_out --retain_options` 里的单个文件
  逐字节相同，对拍用）；
- `runtime/2`：生成模块 `descriptor/0` 用的版本，先剥掉 SOURCE 保留级的选项
  （与 protoc 嵌进生成代码的 descriptor 一样）。

IR 里自定义选项是 gpb 形状的未知字段列表（`'$unknowns'`），这里转成生成代码用的
`'$unknown'` 原始字节。编码用自举的 `google_protobuf_descriptor_pb`；还没有它时
（自举第一轮）返回 `none`。
""".

-export([encode/1, runtime/2, available/0, to_msg/1]).

-define(DESC, google_protobuf_descriptor_pb).
-define(DESC_FILE, <<"google/protobuf/descriptor.proto">>).

-doc "自举的 descriptor 模块是否可用。".
-spec available() -> boolean().
available() ->
    case code:ensure_loaded(?DESC) of
        {module, ?DESC} ->
            try ?DESC:descriptor() of _ -> true
            catch error:descriptor_not_generated -> true
            end;
        _ -> false
    end.

-doc "完整编码一个文件的 IR。".
-spec encode(map()) -> binary() | none.
encode(Ir) ->
    case available() of
        true -> iolist_to_binary(?DESC:encode_msg(to_msg(Ir), 'google.protobuf.FileDescriptorProto'));
        false -> none
    end.

-doc "运行时保留级的 descriptor（剥掉 SOURCE 保留级的选项）。".
-spec runtime(binary(), bpc_front:result()) -> binary() | none.
runtime(File, #{irs := Irs}) ->
    Ir = maps:get(File, Irs),
    case maps:find(?DESC_FILE, Irs) of
        {ok, DescIr} -> encode(strip(Ir, ctx(DescIr, Irs)));
        error -> encode(Ir)
    end.

%%====================================================================
%% IR → 消息 map
%%====================================================================

-doc "把 IR 里 gpb 形状的未知字段换成原始字节（递归）。".
-spec to_msg(term()) -> term().
to_msg(M) when is_map(M) ->
    M1 = maps:map(fun(_K, V) -> to_msg(V) end, maps:remove('$unknowns', M)),
    case maps:get('$unknowns', M, []) of
        [] -> M1;
        Us -> M1#{'$unknown' => iolist_to_binary([unknown(U) || U <- Us])}
    end;
to_msg(L) when is_list(L) ->
    [to_msg(X) || X <- L];
to_msg(X) ->
    X.

unknown({varint, N, V}) -> [bpb_wire:encode_tag(N, varint), bpb_wire:encode_varint(V)];
unknown({fixed64, N, V}) -> [bpb_wire:encode_tag(N, i64), <<V:64/little>>];
unknown({fixed32, N, V}) -> [bpb_wire:encode_tag(N, i32), <<V:32/little>>];
unknown({length_delimited, N, V}) -> [bpb_wire:encode_tag(N, len), bpb_wire:encode_len(V)];
unknown({group, N, Fs}) ->
    [bpb_wire:encode_tag(N, sgroup), [unknown(F) || F <- Fs], bpb_wire:encode_tag(N, egroup)].

%%====================================================================
%% 剥掉 SOURCE 保留级的选项
%%====================================================================

ctx(DescIr, Irs) ->
    Msgs = maps:from_list(desc_msgs(maps:get(message_type, DescIr), <<"google.protobuf">>)),
    Exts = maps:from_list(
             [{{Ext, Num}, X} || {_F, Ir} <- maps:to_list(Irs), X <- all_exts(Ir),
                                 #{extendee := <<$., Ext/binary>>, number := Num} <- [X]]),
    #{msgs => Msgs, exts => Exts}.

desc_msgs(Ms, Scope) ->
    lists:append([[{<<Scope/binary, ".", N/binary>>, M}
                   | desc_msgs(maps:get(nested_type, M), <<Scope/binary, ".", N/binary>>)]
                  || #{name := N} = M <- Ms]).

all_exts(Ir) ->
    maps:get(extension, Ir) ++ lists:append([msg_exts(M) || M <- maps:get(message_type, Ir)]).

msg_exts(M) ->
    maps:get(extension, M) ++ lists:append([msg_exts(S) || S <- maps:get(nested_type, M)]).

strip(Ir, C) ->
    Ir1 = opts(Ir, <<"FileOptions">>, C),
    Ir1#{message_type := [strip_msg(M, C) || M <- maps:get(message_type, Ir)],
         enum_type := [strip_enum(E, C) || E <- maps:get(enum_type, Ir)],
         extension := [opts(X, <<"FieldOptions">>, C) || X <- maps:get(extension, Ir)],
         service := [(opts(S, <<"ServiceOptions">>, C))#{method := [opts(Mth, <<"MethodOptions">>, C)
                                                                    || Mth <- maps:get(method, S)]}
                     || S <- maps:get(service, Ir)]}.

strip_msg(M, C) ->
    M1 = opts(M, <<"MessageOptions">>, C),
    M1#{field := [opts(F, <<"FieldOptions">>, C) || F <- maps:get(field, M)],
        extension := [opts(F, <<"FieldOptions">>, C) || F <- maps:get(extension, M)],
        nested_type := [strip_msg(S, C) || S <- maps:get(nested_type, M)],
        enum_type := [strip_enum(E, C) || E <- maps:get(enum_type, M)],
        oneof_decl := [opts(O, <<"OneofOptions">>, C) || O <- maps:get(oneof_decl, M)],
        extension_range := [opts(R, <<"ExtensionRangeOptions">>, C)
                            || R <- maps:get(extension_range, M)]}.

strip_enum(E, C) ->
    E1 = opts(E, <<"EnumOptions">>, C),
    E1#{value := [opts(V, <<"EnumValueOptions">>, C) || V <- maps:get(value, E)]}.

opts(#{options := O} = D, Type, C) when is_map(O) ->
    D#{options := strip_value(O, <<"google.protobuf.", Type/binary>>, C)};
opts(D, _Type, _C) ->
    D.

%% 选项消息：已知字段按 descriptor.proto 里的 retention 剥，未知字段（自定义选项）按扩展定义剥
strip_value(O, Type, #{msgs := Msgs, exts := Exts} = C) ->
    case maps:find(Type, Msgs) of
        error -> O;
        {ok, MsgIr} ->
            Fields = maps:from_list([{binary_to_atom(N), F} || #{name := N} = F <- maps:get(field, MsgIr)]),
            maps:fold(
              fun('$unknowns', Us, Acc) ->
                      Acc#{'$unknowns' => [U || U <- Us, not source_ext(Type, element(2, U), Exts)]};
                 (K, V, Acc) ->
                      case maps:find(K, Fields) of
                          {ok, F} ->
                              case source(F) of
                                  true -> Acc;
                                  false -> Acc#{K => sub(F, V, C)}
                              end;
                          error -> Acc#{K => V}
                      end
              end, #{}, O)
    end.

sub(#{type := 'TYPE_MESSAGE', type_name := <<$., T/binary>>}, V, C) when is_map(V) ->
    strip_value(V, T, C);
sub(#{type := 'TYPE_MESSAGE', type_name := <<$., T/binary>>}, V, C) when is_list(V) ->
    [strip_value(X, T, C) || X <- V];
sub(_F, V, _C) ->
    V.

source(F) ->
    maps:get(retention, maps:get(options, F, #{}), undefined) =:= 'RETENTION_SOURCE'.

source_ext(Type, Num, Exts) ->
    case maps:find({Type, Num}, Exts) of
        {ok, X} -> source(X);
        error -> false
    end.
