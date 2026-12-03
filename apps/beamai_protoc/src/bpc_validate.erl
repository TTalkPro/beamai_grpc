-module(bpc_validate).
-moduledoc """
protoc 在选项解释、特性解析之后做的语义校验，消息措辞、位置、先后顺序都照 protoc
（`descriptor.cc` 的 `ValidateOptions` 一族、`ValidateNamingStyle`、`ValidateProtoLimits`、
`DetectMapConflicts`，`symbol_checker.cc`）：

- `options/3`：`ValidateOptions`，按 protoc 的访问顺序（文件；消息 → 它的枚举（含值）→
  oneof → 字段 → 嵌套消息 → 扩展 → 扩展范围；文件级枚举、扩展、服务（含方法））；
- `map_conflicts/3`：map entry 与同名嵌套类型 / 字段 / 枚举 / oneof 冲突（protoc 只在
  已经出错时才做）；
- `naming/3`：命名风格（`enforce_naming_style` ≥ STYLE2024 的元素）；
- `limits/3`：规模上限（edition 2026 起缺省开启）；
- `visibility/3`：STRICT 下嵌套类型不能 `export`。

调用方（`bpc_front`）负责闸门：前一步有错误就不做后一步。
""".

-export([options/3, map_conflicts/3, naming/3, limits/3, visibility/3]).

-define(MAX_NUMBER, 536870911).
-define(MAX_INT32, 2147483647).
-define(NAMING_OPT_OUT, " (features.enforce_naming_style = STYLE_LEGACY can be used to opt out of "
                        "this check)").
-define(COLLISION_OPT_OUT, " (features.enforce_naming_style = STYLE2024 can be used to opt out of "
                           "this check)").
-define(LIMITS_OPT_OUT, " (features.enforce_proto_limits = LEGACY_NO_EXPLICIT_LIMITS can be used "
                        "to opt out of this check)").
-define(CUSTOM_OPTION_EXTENDEES,
        [<<"google.protobuf.", N/binary>> || N <- [<<"FileOptions">>, <<"MessageOptions">>,
                                                   <<"FieldOptions">>, <<"EnumOptions">>,
                                                   <<"EnumValueOptions">>, <<"ServiceOptions">>,
                                                   <<"MethodOptions">>, <<"OneofOptions">>,
                                                   <<"ExtensionRangeOptions">>]]).

%%====================================================================
%% 访问
%%====================================================================

%% 元素：{file, Ir} | {message, Full, M, Nested} | {enum, Full, Scope, E} |
%%       {enum_value, Full, EnumFull, V} | {oneof, Full, MsgFull, O, Index} |
%%       {field, Full, Containing, F, IsExt} | {ext_range, MsgFull, R, I} |
%%       {service, Full, S} | {method, Full, M}
visit(Ir) ->
    Pkg = maps:get(package, Ir, <<>>),
    [{file, Ir}]
        ++ lists:append([visit_message(M, Pkg, false) || M <- maps:get(message_type, Ir)])
        ++ lists:append([visit_enum(E, Pkg) || E <- maps:get(enum_type, Ir)])
        ++ [{field, join(Pkg, maps:get(name, X)), ext_extendee(X), X, true}
            || X <- maps:get(extension, Ir)]
        ++ lists:append([visit_service(S, Pkg) || S <- maps:get(service, Ir)]).

visit_message(#{name := N} = M, Scope, Nested) ->
    Full = join(Scope, N),
    [{message, Full, M, Nested}]
        ++ lists:append([visit_enum(E, Full) || E <- maps:get(enum_type, M)])
        ++ [{oneof, join(Full, ON), Full, O, I}
            || {I, #{name := ON} = O} <- indexed(maps:get(oneof_decl, M))]
        ++ [{field, join(Full, FN), Full, F, false} || #{name := FN} = F <- maps:get(field, M)]
        ++ lists:append([visit_message(Sub, Full, true) || Sub <- maps:get(nested_type, M)])
        ++ [{field, join(Full, XN), ext_extendee(X), X, true}
            || #{name := XN} = X <- maps:get(extension, M)]
        ++ [{ext_range, Full, R, I} || {I, R} <- indexed(maps:get(extension_range, M))].

visit_enum(#{name := N} = E, Scope) ->
    Full = join(Scope, N),
    [{enum, Full, Scope, E} | [{enum_value, join(Scope, VN), Full, V}
                               || #{name := VN} = V <- maps:get(value, E)]].

visit_service(#{name := N} = S, Pkg) ->
    Full = join(Pkg, N),
    [{service, Full, S} | [{method, join(Full, MN), M} || #{name := MN} = M <- maps:get(method, S)]].

ext_extendee(#{extendee := <<$., E/binary>>}) -> E;
ext_extendee(#{extendee := E}) -> E.

%%====================================================================
%% ValidateOptions
%%====================================================================

-doc "protoc `ValidateOptions`：返回诊断（错误与警告），按产生顺序。".
-spec options(map(), map(), map()) -> [bpc_diag:diag()].
options(Ir, Res, V0) ->
    V = prepare(Ir, Res, V0),
    lists:foldl(fun(Elem, Acc) -> Acc ++ validate(Elem, Acc, V) end, [], visit(Ir)).

validate({file, Ir}, _Acc, V) ->
    file_features(Ir, V) ++ lite_imports(Ir, V) ++
        case edition(V) of
            'EDITION_PROTO3' -> proto3_file(Ir, V);
            _ -> []
        end;
validate({message, Full, M, _}, _Acc, V) ->
    json_names(Full, M, V) ++ ext_range_options(Full, M, V);
validate({field, Full, Containing, F, IsExt}, Acc, V) ->
    field_options(Full, Containing, F, IsExt, Acc, V);
validate({enum, Full, _Scope, E}, _Acc, V) ->
    enum_options(Full, E, V);
validate({enum_value, Full, _Enum, Val}, _Acc, V) ->
    enum_value_options(Full, Val, V);
validate({service, Full, _S}, _Acc, V) ->
    FileOpts = opts(maps:get(ir, V)),
    case lite(maps:get(ir, V)) andalso (maps:get(cc_generic_services, FileOpts, false) orelse
                                        maps:get(java_generic_services, FileOpts, false)) of
        true -> [err(V, loc(V, Full, {name, service}),
                     "Files with optimize_for = LITE_RUNTIME cannot define services unless you "
                     "set both options cc_generic_services and java_generic_services to false.")];
        false -> []
    end;
validate(_, _Acc, _V) ->
    [].

%%--------------------------------------------------------------------
%% 文件

file_features(Ir, V) ->
    case legacy(V) of
        true -> [];
        false ->
            Pos = loc(V, file, editions),
            [err(V, Pos, "Required presence can't be specified by default.")
             || feature(file, field_presence, V) =:= 'LEGACY_REQUIRED']
                ++ [err(V, Pos, "File option java_string_check_utf8 is not allowed under editions. "
                                "Use the (pb.java).utf8_validation feature to control this behavior.")
                    || maps:get(java_string_check_utf8, opts(Ir), false) =:= true]
    end.

lite_imports(Ir, V) ->
    case lite(Ir) of
        true -> [];
        false ->
            Irs = maps:get(irs, V),
            case [D || D <- maps:get(dependency, Ir), is_map_key(D, Irs), lite(maps:get(D, Irs))] of
                [D | _] ->
                    [err(V, loc(V, {import, D}, import),
                         ["Files that do not use optimize_for = LITE_RUNTIME cannot import files "
                          "which do use this option.  This file is not lite, but it imports \"", D,
                          "\" which is."])];
                [] -> []
            end
    end.

proto3_file(Ir, V) ->
    Pkg = maps:get(package, Ir, <<>>),
    lists:append([proto3_field(join(Pkg, maps:get(name, X)), ext_extendee(X), X, true, V)
                  || X <- maps:get(extension, Ir)])
        ++ lists:append([proto3_message(M, Pkg, V) || M <- maps:get(message_type, Ir)]).

proto3_message(#{name := N} = M, Scope, V) ->
    Full = join(Scope, N),
    lists:append([proto3_message(Sub, Full, V) || Sub <- maps:get(nested_type, M)])
        ++ lists:append([proto3_field(join(Full, FN), Full, F, false, V)
                         || #{name := FN} = F <- maps:get(field, M)])
        ++ lists:append([proto3_field(join(Full, XN), ext_extendee(X), X, true, V)
                         || #{name := XN} = X <- maps:get(extension, M)])
        ++ [err(V, loc(V, {range, Full, extensions, 0}, number),
                "Extension ranges are not allowed in proto3.")
            || maps:get(extension_range, M) =/= []]
        ++ [err(V, loc(V, Full, {name, message}), "MessageSet is not supported in proto3.")
            || message_set(M)].

proto3_field(Full, Containing, F, IsExt, V) ->
    [err(V, loc(V, Full, extendee), "Extensions in proto3 are only allowed for defining options.")
     || IsExt, not lists:member(Containing, ?CUSTOM_OPTION_EXTENDEES)]
        ++ [err(V, loc(V, Full, type), "Required fields are not allowed in proto3.")
            || required(Full, F, V)]
        ++ [err(V, loc(V, Full, default_value), "Explicit default values are not allowed in proto3.")
            || is_map_key(default_value, F)]
        ++ case enum_type(F) of
               {ok, E} ->
                   [err(V, loc(V, Full, type),
                        ["Enum type \"", E, "\" is not an open enum, but is used in \"", Containing,
                         "\" which is a proto3 message type."])
                    || closed_enum(E, V)];
               error -> []
           end
        ++ [err(V, loc(V, Full, type), "Groups are not supported in proto3 syntax.")
            || maps:get(type, F, undefined) =:= 'TYPE_GROUP'].

%%--------------------------------------------------------------------
%% 消息：JSON 名唯一性、扩展范围选项

json_names(Full, M, V) ->
    case maps:get(deprecated_legacy_json_field_conflicts, opts(M), false) of
        true -> [];
        false -> json_names(Full, M, false, V) ++ json_names(Full, M, true, V)
    end.

json_names(Full, M, UseCustom, V) ->
    Legacy = feature(Full, json_format, V) =:= 'LEGACY_BEST_EFFORT',
    {Ds, _} =
        lists:foldl(
          fun(#{name := FN} = F, {Acc, Seen}) ->
                  FFull = join(Full, FN),
                  Default = bpc_symbols:json_name(FN),
                  {Name, Custom} =
                      case UseCustom andalso custom_json(FFull, V)
                          andalso maps:get(json_name, F) =/= Default of
                          true -> {maps:get(json_name, F), true};
                          false -> {Default, false}
                      end,
                  Pos = loc(V, FFull, {name, field}),
                  case Custom andalso looks_like_extension(Name) of
                      true ->
                          {Acc ++ [err(V, Pos, ["The custom JSON name of field \"", FN, "\" (\"", Name,
                                                "\") is invalid: JSON names may not start with '[' "
                                                "and end with ']'."])], Seen};
                      false ->
                          case lists:keyfind(Name, 1, Seen) of
                              false -> {Acc, Seen ++ [{Name, FN, Custom}]};
                              {_, _, MCustom} when UseCustom, not Custom, not MCustom -> {Acc, Seen};
                              {MName, MField, MCustom} ->
                                  Suffix = case Name =:= MName of
                                               true -> "";
                                               false -> [" (\"", MName, "\")"]
                                           end,
                                  Msg = ["The ", kind(Custom), " JSON name of field \"", FN, "\" (\"",
                                         Name, "\") conflicts with the ", kind(MCustom),
                                         " JSON name of field \"", MField, "\"", Suffix, "."],
                                  D = case Legacy andalso (not Custom orelse not MCustom) of
                                          true -> warn(V, Pos, Msg);
                                          false -> err(V, Pos, Msg)
                                      end,
                                  {Acc ++ [D], Seen}
                          end
                  end
          end, {[], []}, maps:get(field, M)),
    Ds.

kind(true) -> "custom";
kind(false) -> "default".

looks_like_extension(<<$[, _/binary>> = N) -> binary:last(N) =:= $];
looks_like_extension(_) -> false.

custom_json(FFull, V) -> loc(V, FFull, json_name) =/= none.

ext_range_options(Full, M, V) ->
    Max = case message_set(M) of
              true -> ?MAX_INT32;
              false -> ?MAX_NUMBER
          end,
    ext_ranges(indexed(maps:get(extension_range, M)), Full, Max, [], V).

ext_ranges([], _Full, _Max, _Names, _V) ->
    [];
ext_ranges([{I, #{'end' := E} = R} | Rest], Full, Max, Names, V) ->
    D1 = [err(V, loc(V, Full, number), ["Extension numbers cannot be greater than ", int(Max), "."])
          || E > Max + 1],
    ROpts = opts(R),
    case maps:get(declaration, ROpts, []) of
        [] -> D1 ++ ext_ranges(Rest, Full, Max, Names, V);
        Decls ->
            case maps:get(verification, ROpts, undefined) of
                'UNVERIFIED' ->
                    D1 ++ [err(V, loc(V, {range, Full, extensions, I}, extendee),
                               "Cannot mark the extension range as UNVERIFIED when it has "
                               "extension(s) declared.")];
                _ ->
                    {D2, Names2} = declarations(Decls, R, I, Full, Names, V),
                    D1 ++ D2 ++ ext_ranges(Rest, Full, Max, Names2, V)
            end
    end.

declarations(Decls, #{start := S, 'end' := E}, I, Full, Names0, V) ->
    NumPos = loc(V, {range, Full, extensions, I}, number),
    Other = loc(V, {range, Full, extensions, I}, other),
    decls(Decls, S, E, NumPos, Other, [], Names0, [], V).

decls([], _S, _E, _NP, _O, _Nums, Names, Acc, _V) ->
    {Acc, Names};
decls([D | Rest], S, E, NP, O, Nums, Names, Acc, V) ->
    N = maps:get(number, D, 0),
    A1 = [err(V, NP, ["Extension declaration number ", int(N), " is not in the extension range."])
          || N < S orelse N >= E],
    A2 = [err(V, NP, ["Extension declaration number ", int(N), " is declared multiple times."])
          || lists:member(N, Nums)],
    HasName = is_map_key(full_name, D),
    HasType = is_map_key(type, D),
    case HasName andalso HasType of
        false ->
            A3 = [err(V, O, ["Extension declaration #", int(N),
                             " should have both \"full_name\" and \"type\" set."])
                  || HasName =/= HasType orelse not maps:get(reserved, D, false)],
            decls(Rest, S, E, NP, O, [N | Nums], Names, Acc ++ A1 ++ A2 ++ A3, V);
        true ->
            FN = maps:get(full_name, D),
            case lists:member(FN, Names) of
                true ->
                    %% protoc 在这里 return：这个范围后面的声明不再检查
                    {Acc ++ A1 ++ A2 ++ [err(V, O, ["Extension field name \"", FN,
                                                    "\" is declared multiple times."])], Names};
                false ->
                    T = maps:get(type, D),
                    A3 = decl_symbol(FN, O, V)
                        ++ case non_message_type(T) of
                               true -> [];
                               false -> decl_symbol(T, O, V)
                           end,
                    decls(Rest, S, E, NP, O, [N | Nums], [FN | Names], Acc ++ A1 ++ A2 ++ A3, V)
            end
    end.

decl_symbol(<<$., _/binary>> = Sym, Pos, V) ->
    case qualified_name(Sym) of
        true -> [];
        false -> [err(V, Pos, ["\"", Sym, "\" contains invalid identifiers."])]
    end;
decl_symbol(Sym, Pos, V) ->
    [err(V, Pos, ["\"", Sym, "\" must have a leading dot to indicate the fully-qualified scope."])].

%% protoc ValidateQualifiedName
qualified_name(<<>>) -> false;
qualified_name(Name) -> qualified_name(Name, false).

qualified_name(<<>>, LastDot) -> not LastDot;
qualified_name(<<$., _/binary>>, true) -> false;
qualified_name(<<$., R/binary>>, false) -> qualified_name(R, true);
qualified_name(<<C, R/binary>>, _) when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9;
                                        C =:= $_ ->
    qualified_name(R, false);
qualified_name(_, _) -> false.

non_message_type(T) ->
    lists:member(T, [<<"double">>, <<"float">>, <<"int64">>, <<"uint64">>, <<"int32">>,
                     <<"fixed32">>, <<"fixed64">>, <<"bool">>, <<"string">>, <<"bytes">>,
                     <<"uint32">>, <<"enum">>, <<"sfixed32">>, <<"sfixed64">>, <<"sint32">>,
                     <<"sint64">>]).

%%--------------------------------------------------------------------
%% 字段

field_options(Full, Containing, F, IsExt, Acc, V) ->
    FOpts = opts(F),
    Type = maps:get(type, F, undefined),
    Repeated = maps:get(label, F) =:= 'LABEL_REPEATED',
    OptName = loc(V, Full, json_name),
    TypePos = loc(V, Full, type),
    D1 = case feature_support_field(Full, F, V) of
             ok -> [];
             {error, Msg} -> [err(V, OptName, Msg)]
         end,
    D2 = field_features(Full, Containing, F, IsExt, V),
    D3 = [err(V, TypePos, "ctype option is not allowed under edition 2024 and beyond. Use the "
                          "feature string_type = VIEW|CORD|STRING|... instead.")
          || edition_at_least('EDITION_2024', V), is_map_key(ctype, FOpts)],
    Lazy = maps:get(lazy, FOpts, false) =:= true,
    Unverified = maps:get(unverified_lazy, FOpts, false) =:= true,
    D4 = case Lazy orelse Unverified of
             false -> [];
             true ->
                 [err(V, TypePos, "[lazy = true] can only be specified for submessage fields.")
                  || Type =/= 'TYPE_MESSAGE']
                     ++ [err(V, TypePos, "Extensions cannot be marked as unverified_lazy.")
                         || Unverified, IsExt]
         end,
    D5 = [err(V, TypePos, "[packed = true] can only be specified for repeated primitive fields.")
          || maps:get(packed, FOpts, false) =:= true, not packable(F)],
    D6 = case find_msg(Containing, V) of
             {ok, _, CM, _} ->
                 case message_set(CM) of
                     true when IsExt ->
                         [err(V, TypePos, "Extensions of MessageSets must be optional messages.")
                          || required(Full, F, V) orelse Repeated orelse Type =/= 'TYPE_MESSAGE'];
                     true ->
                         [err(V, loc(V, Full, {name, field}),
                              "MessageSets cannot have fields, only extensions.")];
                     false -> []
                 end;
             error -> []
         end,
    D7 = case IsExt andalso lite(maps:get(ir, V)) andalso find_msg(Containing, V) of
             {ok, CFile, _, _} ->
                 [err(V, loc(V, Full, extendee),
                      "Extensions to non-lite types can only be declared in non-lite files.  Note "
                      "that you cannot extend a non-lite type to contain a lite type, but the "
                      "reverse is allowed.")
                  || not lite(file_ir(CFile, V))];
             _ -> []
         end,
    D8 = map_field(Full, Containing, F, V),
    D9 = jstype(F, TypePos, V),
    D10 = [err(V, OptName, "option json_name is not allowed on extension fields.")
           || IsExt, custom_json(Full, V),
              maps:get(json_name, F) =/= bpc_symbols:json_name(maps:get(name, F))],
    D11 = [err(V, OptName, "json_name cannot have embedded null characters.")
           || binary:match(maps:get(json_name, F, <<>>), <<0>>) =/= nomatch],
    Pre = D1 ++ D2 ++ D3 ++ D4 ++ D5 ++ D6 ++ D7 ++ D8 ++ D9 ++ D10 ++ D11,
    Pre ++ case IsExt of
               true -> ext_declaration(Full, Containing, F, Acc ++ Pre, V);
               false -> []
           end.

field_features(Full, Containing, F, IsExt, V) ->
    case edition_at_least('EDITION_2023', V) of
        false -> [];
        true ->
            NamePos = loc(V, Full, {name, field}),
            FOpts = opts(F),
            Explicit = maps:get(features, FOpts, #{}),
            Repeated = maps:get(label, F) =:= 'LABEL_REPEATED',
            R = res(Full, V),
            HasPresence = maps:get(has_presence, R, true),
            Type = maps:get(type, F, undefined),
            D1 = [err(V, NamePos, "Field option packed is not allowed under editions.  Use the "
                                  "repeated_field_encoding feature to control this behavior.")
                  || is_map_key(packed, FOpts)],
            D2 = case not Repeated andalso not HasPresence of
                     false -> [];
                     true ->
                         [err(V, NamePos, "Implicit presence fields can't specify defaults.")
                          || is_map_key(default_value, F)]
                             ++ case enum_type(F) of
                                    {ok, E} ->
                                        [err(V, NamePos, "Implicit presence enum fields must "
                                                         "always be open.")
                                         || closed_enum(E, V)];
                                    error -> []
                                end
                 end,
            D3 = [err(V, NamePos, "Extensions can't be required.") || IsExt, required(Full, F, V)],
            InMapEntry = case find_msg(Containing, V) of
                             {ok, _, CM, _} -> map_entry(CM);
                             error -> false
                         end,
            case InMapEntry of
                true -> D1 ++ D2 ++ D3;
                false ->
                    D4 = case maps:find(field_presence, Explicit) of
                             error -> [];
                             {ok, P} ->
                                 InOneof = is_map_key(oneof_index, F)
                                     andalso not maps:get(proto3_optional, F, false),
                                 if
                                     InOneof ->
                                         [err(V, NamePos, "Oneof fields can't specify field presence.")];
                                     Repeated ->
                                         [err(V, NamePos, "Repeated fields can't specify field presence.")];
                                     IsExt, P =/= 'LEGACY_REQUIRED' ->
                                         [err(V, NamePos, "Extensions can't specify field presence.")];
                                     P =:= 'IMPLICIT' ->
                                         case message_typed(F) of
                                             true -> [err(V, NamePos, "Message fields can't specify "
                                                                      "implicit presence.")];
                                             false -> []
                                         end;
                                     true -> []
                                 end
                         end,
                    D5 = [err(V, NamePos, "Only repeated fields can specify repeated field encoding.")
                          || not Repeated, is_map_key(repeated_field_encoding, Explicit)],
                    D6 = [err(V, NamePos, "Only string fields can specify utf8 validation.")
                          || Type =/= 'TYPE_STRING', not string_map(F, V),
                             is_map_key(utf8_validation, Explicit)],
                    D7 = [err(V, NamePos, "Only repeated primitive fields can specify PACKED "
                                          "repeated field encoding.")
                          || not packable(F),
                             maps:get(repeated_field_encoding, Explicit, undefined) =:= 'PACKED'],
                    D8 = [err(V, NamePos, "Only message fields can specify message encoding.")
                          || not message_typed(F) orelse is_map_field(F, V),
                             is_map_key(message_encoding, Explicit)],
                    D1 ++ D2 ++ D3 ++ D4 ++ D5 ++ D6 ++ D7 ++ D8
            end
    end.

map_field(Full, Containing, F, V) ->
    case is_map_field(F, V) of
        false -> [];
        true ->
            <<$., EntryFull/binary>> = maps:get(type_name, F),
            {ok, _, Entry, _} = find_msg(EntryFull, V),
            EntryName = maps:get(name, Entry),
            EntryParent = parent_of(EntryFull),
            TypePos = loc(V, Full, type),
            D1 = case maps:get(label, F) =/= 'LABEL_REPEATED'
                     orelse EntryName =/= bpc_symbols:map_entry_name(maps:get(name, F))
                     orelse Containing =/= EntryParent of
                     false -> [];
                     true ->
                         Maybe = case EntryParent of
                                     <<>> -> [];
                                     _ ->
                                         case bpc_symbols:lookup(EntryName, EntryParent, types,
                                                                 {maps:get(table, V), maps:get(scope, V)}) of
                                             {ok, Alt, _} when Alt =/= EntryFull ->
                                                 [" Maybe you meant \".", Alt, "\"?"];
                                             _ -> []
                                         end
                                 end,
                         [err(V, TypePos, [EntryFull, " is a synthetic MapEntry message type, which "
                                           "is not allowed to be used as a field type.", Maybe])]
                 end,
            D1 ++ map_entry_shape(Entry, TypePos, V)
    end.

map_entry_shape(Entry, TypePos, V) ->
    case maps:get(field, Entry) of
        [#{name := <<"key">>, number := 1, label := 'LABEL_OPTIONAL'} = K,
         #{name := <<"value">>, number := 2, label := 'LABEL_OPTIONAL'} = Val]
          when map_get(extension, Entry) =:= [], map_get(extension_range, Entry) =:= [],
               map_get(nested_type, Entry) =:= [], map_get(enum_type, Entry) =:= [] ->
            D1 = case maps:get(type, K, undefined) of
                     'TYPE_ENUM' -> [err(V, TypePos, "Key in map fields cannot be enum types.")];
                     T when T =:= 'TYPE_FLOAT'; T =:= 'TYPE_DOUBLE'; T =:= 'TYPE_MESSAGE';
                            T =:= 'TYPE_GROUP'; T =:= 'TYPE_BYTES' ->
                         [err(V, TypePos, "Key in map fields cannot be float/double, bytes or "
                                          "message types.")];
                     _ -> []
                 end,
            D2 = case enum_type(Val) of
                     {ok, E} ->
                         case find_enum(E, V) of
                             {ok, #{value := [#{number := N} | _]}} when N =/= 0 ->
                                 [err(V, TypePos, "Enum value in map must define 0 as the first value.")];
                             _ -> []
                         end;
                     error -> []
                 end,
            D1 ++ D2;
        _ ->
            [err(V, TypePos, "map_entry should not be set explicitly. Use map<KeyType, ValueType> "
                             "instead.")]
    end.

jstype(F, TypePos, V) ->
    case maps:get(jstype, opts(F), 'JS_NORMAL') of
        'JS_NORMAL' -> [];
        JS ->
            case lists:member(maps:get(type, F, undefined),
                              ['TYPE_UINT64', 'TYPE_INT64', 'TYPE_SINT64', 'TYPE_FIXED64',
                               'TYPE_SFIXED64']) of
                true when JS =:= 'JS_STRING'; JS =:= 'JS_NUMBER' -> [];
                true ->
                    [err(V, TypePos, ["Illegal jstype for int64, uint64, sint64, fixed64 or sfixed64 "
                                      "field: ", atom_to_binary(JS)])];
                false ->
                    [err(V, TypePos, "jstype is only allowed on int64, uint64, sint64, fixed64 or "
                                     "sfixed64 fields.")]
            end
    end.

ext_declaration(Full, Extendee, #{number := Num} = F, SoFar, V) ->
    Skip = lists:member(Extendee, ?CUSTOM_OPTION_EXTENDEES)
        orelse lists:member(Extendee, [<<"google.protobuf.ServiceOptions">>]),
    case Skip orelse find_msg(Extendee, V) of
        true -> [];
        error -> [];
        {ok, ExtFile, ExtMsg, _} ->
            Range = [R || #{start := S, 'end' := E} = R <- maps:get(extension_range, ExtMsg),
                          S =< Num, Num < E],
            case {Range, ExtFile =:= <<"google/protobuf/descriptor.proto">>} of
                {[R | _], false} ->
                    ROpts = opts(R),
                    Decls = maps:get(declaration, ROpts, []),
                    Pos = loc(V, Full, extendee),
                    case [D || #{number := DN} = D <- Decls, DN =:= Num] of
                        [#{reserved := true} | _] ->
                            [err(V, Pos, ["Cannot use number ", int(Num), " for extension field ",
                                          Full, ", as it is reserved in the extension declarations "
                                          "for message ", Extendee, "."])];
                        [D | _] ->
                            check_declaration(Full, Extendee, F, D, Pos, SoFar, V);
                        [] when Decls =/= [];
                                map_get(verification, ROpts) =:= 'DECLARATION' ->
                            [err(V, Pos, ["Missing extension declaration for field ", Full,
                                          " with number ", int(Num), " in extendee message ",
                                          Extendee, ". An extension range must declare for all "
                                          "extension fields if its verification state is "
                                          "DECLARATION or there's any declaration in the range "
                                          "already. Otherwise, consider splitting up the range."])];
                        [] -> []
                    end;
                _ -> []
            end
    end.

check_declaration(Full, Extendee, #{number := Num} = F, D, Pos, SoFar, V) ->
    D1 = case maps:find(type, D) of
             {ok, T} when T =/= <<>> ->
                 case bpc_diag:errors(SoFar) of
                     [_ | _] -> [];
                     [] ->
                         Actual = case maps:get(type, F) of
                                      Tp when Tp =:= 'TYPE_MESSAGE'; Tp =:= 'TYPE_ENUM';
                                              Tp =:= 'TYPE_GROUP' -> maps:get(type_name, F);
                                      Tp -> type_name(Tp)
                                  end,
                         Expected = case non_message_type(T) orelse binary:first(T) =:= $. of
                                        true -> T;
                                        false -> <<$., T/binary>>
                                    end,
                         [err(V, Pos, ["\"", Extendee, "\" extension field ", int(Num),
                                       " is expected to be type \"", Expected, "\", not \"",
                                       Actual, "\"."])
                          || Expected =/= Actual]
                 end;
             _ -> []
         end,
    D2 = case maps:find(full_name, D) of
             {ok, DN} when DN =/= <<>> ->
                 Actual2 = <<$., Full/binary>>,
                 [err(V, Pos, ["\"", Extendee, "\" extension field ", int(Num),
                               " is expected to have field name \"", DN, "\", not \"", Actual2,
                               "\"."])
                  || DN =/= Actual2];
             _ -> []
         end,
    IsRep = maps:get(repeated, D, false),
    D3 = [err(V, Pos, ["\"", Extendee, "\" extension field ", int(Num), " is expected to be ",
                       case IsRep of true -> "repeated"; false -> "optional" end, "."])
          || IsRep =/= (maps:get(label, F) =:= 'LABEL_REPEATED')],
    D1 ++ D2 ++ D3.

type_name(T) ->
    "TYPE_" ++ Rest = atom_to_list(T),
    list_to_binary(string:lowercase(Rest)).

%%--------------------------------------------------------------------
%% feature_support（protoc FeatureResolver::ValidateFeatureSupport 一族）

feature_support_field(Full, F, V) ->
    Parent = maps:get(feature_support, opts(F), undefined),
    case support(Parent, Full, V) of
        ok ->
            case {Parent, enum_type(F)} of
                {undefined, _} -> ok;
                {_, {ok, E}} ->
                    case find_enum(E, V) of
                        {ok, #{value := Vals}} ->
                            first_error([fun() -> enum_value_support(Parent, E, Val, Full, V) end
                                         || Val <- Vals]);
                        error -> ok
                    end;
                _ -> ok
            end;
        Err -> Err
    end.

enum_value_support(Parent, Enum, #{name := VN} = Val, FieldFull, V) ->
    case maps:get(feature_support, opts(Val), undefined) of
        undefined -> ok;
        Own ->
            VFull = join(parent_of(Enum), VN),
            S = maps:merge(Parent, Own),
            case support(S, VFull, V) of
                ok ->
                    Ed = fun(Key, M) -> ed(maps:get(Key, M, 'EDITION_UNKNOWN'), V) end,
                    first_cond(
                      [{Ed(edition_introduced, S) < Ed(edition_introduced, Parent),
                        ["value ", VFull, " was introduced before ", FieldFull, " was."]},
                       {is_map_key(edition_removed, Parent) andalso
                            Ed(edition_removed, S) > Ed(edition_removed, Parent),
                        ["value ", VFull, " was removed after ", FieldFull, " was."]},
                       {is_map_key(edition_deprecated, Parent) andalso
                            Ed(edition_deprecated, S) > Ed(edition_deprecated, Parent),
                        ["value ", VFull, " was deprecated after ", FieldFull, " was."]}]);
                Err -> Err
            end
    end.

support(undefined, _Name, _V) -> ok;
support(S, Name, V) ->
    Ed = fun(Key) -> ed(maps:get(Key, S, 'EDITION_UNKNOWN'), V) end,
    HasDep = is_map_key(edition_deprecated, S),
    HasRem = is_map_key(edition_removed, S),
    first_cond(
      [{HasDep andalso Ed(edition_deprecated) < Ed(edition_introduced),
        [Name, " was deprecated before it was introduced."]},
       {HasDep andalso not is_map_key(deprecation_warning, S),
        [Name, " is deprecated but does not specify a deprecation warning."]},
       {not HasDep andalso is_map_key(deprecation_warning, S),
        [Name, " specifies a deprecation warning but is not marked deprecated in any edition."]},
       {HasRem andalso Ed(edition_deprecated) >= Ed(edition_removed),
        [Name, " was deprecated after it was removed."]},
       {HasRem andalso Ed(edition_removed) < Ed(edition_introduced),
        [Name, " was removed before it was introduced."]},
       {HasRem andalso Ed(edition_introduced) =/= Ed(edition_removed)
            andalso not is_map_key(removal_error, S),
        [Name, " has been removed but does not specify a removal error."]},
       {not HasRem andalso is_map_key(removal_error, S),
        [Name, " specifies a removal error but is not marked removed in any edition."]}]).

first_cond([]) -> ok;
first_cond([{true, Msg} | _]) -> {error, Msg};
first_cond([_ | Rest]) -> first_cond(Rest).

first_error([]) -> ok;
first_error([F | Rest]) ->
    case F() of
        ok -> first_error(Rest);
        Err -> Err
    end.

ed('EDITION_UNKNOWN', _V) -> 0;
ed(E, V) -> bpc_features:edition_number(E, maps:get(features, V)).

%%--------------------------------------------------------------------
%% 枚举

enum_options(Full, #{name := N} = E, V) ->
    Values = maps:get(value, E),
    Scope = parent_of(Full),
    VPos = fun(VN, K) -> loc(V, join(Scope, VN), K) end,
    EOpts = opts(E),
    %% CheckEnumValueUniqueness
    Prefix = << <<(lower(C))>> || <<C>> <= N, C =/= $_ >>,
    LegacyWarn = maps:get(deprecated_legacy_json_field_conflicts, EOpts, false) =:= true
        andalso edition(V) =:= 'EDITION_PROTO2',
    {D1, _} = lists:foldl(
                fun(#{name := VN, number := Num}, {Acc, Seen}) ->
                        Key = pascal(strip_prefix(VN, Prefix)),
                        case lists:keyfind(Key, 1, Seen) of
                            false -> {Acc, Seen ++ [{Key, VN, Num}]};
                            {_, FN, FNum} when FN =/= VN, FNum =/= Num ->
                                Msg = ["Enum name ", VN, " has the same name as ", FN, " if you "
                                       "ignore case and strip out the enum name prefix (if any). "
                                       "(If you are using allow_alias, please assign the same "
                                       "number to each enum value name.)"],
                                D = case LegacyWarn of
                                        true -> warn(V, VPos(VN, {name, enum_value}), Msg);
                                        false -> err(V, VPos(VN, {name, enum_value}), Msg)
                                    end,
                                {Acc ++ [D], Seen};
                            _ -> {Acc, Seen}
                        end
                end, {[], []}, Values),
    D2 = enum_custom_strings(Full, Values, maps:get(allow_alias, EOpts, false) =:= true, VPos, V),
    D3 = case {closed_enum(Full, V), Values} of
             {false, [#{name := V0, number := N0} | _]} when N0 =/= 0 ->
                 [err(V, VPos(V0, number), "The first enum value must be zero for open enums.")];
             _ -> []
         end,
    D4 = case maps:get(allow_alias, EOpts, false) of
             true -> [];
             false ->
                 Used = [Num || #{number := Num} <- Values],
                 {Ds, _} = lists:foldl(
                             fun(#{name := VN, number := Num}, {Acc, Seen}) ->
                                     case lists:keyfind(Num, 1, Seen) of
                                         false -> {Acc, [{Num, join(Scope, VN)} | Seen]};
                                         {_, First} ->
                                             Next = next_value(Num + 1, Used),
                                             Tail = case Next < ?MAX_INT32 of
                                                        true -> [" The next available enum value is ",
                                                                 int(Next), "."];
                                                        false -> []
                                                    end,
                                             {Acc ++ [err(V, VPos(VN, number),
                                                          ["\"", join(Scope, VN), "\" uses the same enum "
                                                           "value as \"", First, "\". If this is "
                                                           "intended, set 'option allow_alias = true;' "
                                                           "to the enum definition.", Tail])], Seen}
                                     end
                             end, {[], []}, Values),
                 Ds
         end,
    D1 ++ D2 ++ D3 ++ D4.

next_value(N, Used) ->
    case lists:member(N, Used) of
        true -> next_value(N + 1, Used);
        false -> N
    end.

enum_custom_strings(_Full, Values, AllowAlias, VPos, V) ->
    {Ds, _, _} =
        lists:foldl(
          fun(#{name := VN, number := Num} = Val, {Acc, ByNum, ByJson}) ->
                  Cur = custom_json_string(Val, V),
                  Pos = VPos(VN, option_value),
                  {A1, ByNum2} =
                      case AllowAlias of
                          false -> {[], ByNum};
                          true ->
                              case lists:keyfind(Num, 1, ByNum) of
                                  false -> {[], ByNum ++ [{Num, VN, Cur}]};
                                  {_, PN, Prim} when Prim =/= Cur ->
                                      {[err(V, Pos, ["Alias values for number ", int(Num),
                                                     " must have the same custom JSON string. \"", VN,
                                                     "\" has ", json_str(Cur), " but primary alias \"",
                                                     PN, "\" has ", json_str(Prim), "."])], ByNum};
                                  _ -> {[], ByNum}
                              end
                      end,
                  Check = fun(Name, IsCustom, {A, BJ}) ->
                                  case lists:keyfind(Name, 1, BJ) of
                                      false -> {A, BJ ++ [{Name, VN, Num}]};
                                      {_, CN, CNum} when CN =/= VN, CNum =/= Num ->
                                          CurType = case IsCustom of true -> "Custom"; false -> "Default" end,
                                          ConfType = case CN =:= Name of true -> "default"; false -> "custom" end,
                                          {A ++ [err(V, Pos, [CurType, " JSON string \"", Name,
                                                              "\" conflicts with ", ConfType,
                                                              " JSON string of \"", CN, "\"."])], BJ};
                                      _ -> {A, BJ}
                                  end
                          end,
                  {A2, ByJson2} = Check(VN, false, {[], ByJson}),
                  {A3, ByJson3} = case Cur of
                                      undefined -> {[], ByJson2};
                                      S -> Check(S, true, {[], ByJson2})
                                  end,
                  {Acc ++ A1 ++ A2 ++ A3, ByNum2, ByJson3}
          end, {[], [], []}, Values),
    Ds.

json_str(undefined) -> "unset";
json_str(S) -> [$", S, $"].

enum_value_options(Full, Val, V) ->
    D1 = case support(maps:get(feature_support, opts(Val), undefined), Full, V) of
             ok -> [];
             {error, Msg} -> [err(V, loc(V, Full, option_name), Msg)]
         end,
    D2 = case custom_json_string(Val, V) of
             undefined -> [];
             S ->
                 Pos = loc(V, Full, option_value),
                 [err(V, Pos, "Custom JSON strings cannot contain embedded null characters.")
                  || binary:match(S, <<0>>) =/= nomatch]
                     ++ case simple_atoi32(S) of
                            {ok, I} when I =/= map_get(number, Val) ->
                                [err(V, Pos, ["Custom JSON string \"", S, "\" parses as integer ",
                                              int(I), ", which does not match the enum value's "
                                              "number ", int(map_get(number, Val)), "."])];
                            _ -> []
                        end
         end,
    D1 ++ D2.

%% (pb.enumvalue.json).string：扩展 998，消息里字段 1 是 string
custom_json_string(Val, _V) ->
    Unknowns = maps:get('$unknowns', opts(Val), []),
    case [B || {length_delimited, 998, B} <- Unknowns] of
        [] -> undefined;
        Bins -> json_string_field(iolist_to_binary(Bins), undefined)
    end.

json_string_field(<<>>, Acc) -> Acc;
json_string_field(Bin, Acc) ->
    {Key, R1} = varint(Bin),
    case Key band 7 of
        0 -> {_, R2} = varint(R1), json_string_field(R2, Acc);
        1 -> <<_:64, R2/binary>> = R1, json_string_field(R2, Acc);
        5 -> <<_:32, R2/binary>> = R1, json_string_field(R2, Acc);
        2 ->
            {Len, R2} = varint(R1),
            <<S:Len/binary, R3/binary>> = R2,
            json_string_field(R3, case Key bsr 3 of 1 -> S; _ -> Acc end)
    end.

varint(Bin) -> varint(Bin, 0, 0).
varint(<<1:1, B:7, R/binary>>, Shift, Acc) -> varint(R, Shift + 7, Acc bor (B bsl Shift));
varint(<<0:1, B:7, R/binary>>, Shift, Acc) -> {Acc bor (B bsl Shift), R}.

%% absl::SimpleAtoi(int32)：可带首尾空白和正负号
simple_atoi32(S) ->
    T = string:trim(S),
    case re:run(T, <<"^[+-]?[0-9]+$">>) of
        {match, _} ->
            I = binary_to_integer(case T of <<$+, R/binary>> -> R; _ -> T end),
            case I >= -(1 bsl 31) andalso I < (1 bsl 31) of
                true -> {ok, I};
                false -> error
            end;
        nomatch -> error
    end.

strip_prefix(Name, Prefix) ->
    case skip_prefix(Name, Prefix) of
        {ok, Rest0} ->
            Rest = string:trim(Rest0, leading, "_"),
            case Rest of
                <<>> -> Name;
                _ -> Rest
            end;
        error -> Name
    end.

skip_prefix(Rest, <<>>) -> {ok, Rest};
skip_prefix(<<>>, _) -> error;
skip_prefix(<<$_, R/binary>>, P) -> skip_prefix(R, P);
skip_prefix(<<C, R/binary>>, <<P, PR/binary>>) ->
    case lower(C) =:= P of
        true -> skip_prefix(R, PR);
        false -> error
    end.

%% protoc EnumValueToPascalCase
pascal(Name) -> pascal(Name, true, <<>>).
pascal(<<>>, _, Acc) -> Acc;
pascal(<<$_, R/binary>>, _, Acc) -> pascal(R, true, Acc);
pascal(<<C, R/binary>>, true, Acc) -> pascal(R, false, <<Acc/binary, (upper(C))>>);
pascal(<<C, R/binary>>, false, Acc) -> pascal(R, false, <<Acc/binary, (lower(C))>>).

lower(C) when C >= $A, C =< $Z -> C + 32;
lower(C) -> C.

upper(C) when C >= $a, C =< $z -> C - 32;
upper(C) -> C.

%%====================================================================
%% DetectMapConflicts（只在已有错误时做）
%%====================================================================

-doc "map entry 与同名嵌套类型 / 字段 / 枚举 / oneof 的冲突。".
-spec map_conflicts(map(), bpc_locs:locs(), binary()) -> [bpc_diag:diag()].
map_conflicts(Ir, Locs, File) ->
    V = #{file => File, locs => Locs},
    Pkg = maps:get(package, Ir, <<>>),
    lists:append([map_conflicts1(M, Pkg, V) || M <- maps:get(message_type, Ir, [])]).

map_conflicts1(#{name := N} = M, Scope, V) ->
    Full = join(Scope, N),
    Pos = loc(V, Full, {name, message}),
    {D1, Seen} = nested_conflicts(maps:get(nested_type, M, []), Full, Pos, [], [], V),
    Entry = fun(Name) ->
                    case lists:keyfind(Name, 1, Seen) of
                        {_, true} -> true;
                        _ -> false
                    end
            end,
    D2 = [err(V, Pos, ["Expanded map entry type ", FN, " conflicts with an existing field."])
          || #{name := FN} <- maps:get(field, M, []), Entry(FN)],
    D3 = [err(V, Pos, ["Expanded map entry type ", EN, " conflicts with an existing enum type."])
          || #{name := EN} <- maps:get(enum_type, M, []), Entry(EN)],
    D4 = [err(V, Pos, ["Expanded map entry type ", ON, " conflicts with an existing oneof type."])
          || #{name := ON} <- maps:get(oneof_decl, M, []), Entry(ON)],
    D1 ++ D2 ++ D3 ++ D4.

nested_conflicts([], _Full, _Pos, Seen, Acc, _V) ->
    {Acc, Seen};
nested_conflicts([#{name := SN} = Sub | Rest], Full, Pos, Seen, Acc, V) ->
    IsEntry = map_entry(Sub),
    case lists:keyfind(SN, 1, Seen) of
        {_, PrevEntry} when PrevEntry; IsEntry ->
            %% protoc 在这里 break：后面的嵌套类型不再检查（也不递归）
            {Acc ++ [err(V, Pos, ["Expanded map entry type ", SN,
                                  " conflicts with an existing nested message type."])], Seen};
        Found ->
            Seen2 = case Found of
                        false -> Seen ++ [{SN, IsEntry}];
                        _ -> Seen
                    end,
            nested_conflicts(Rest, Full, Pos, Seen2, Acc ++ map_conflicts1(Sub, Full, V), V)
    end.

%%====================================================================
%% 命名风格
%%====================================================================

-doc "protoc `ValidateNamingStyle`：对 `enforce_naming_style` ≥ STYLE2024 的元素。".
-spec naming(map(), map(), map()) -> [bpc_diag:diag()].
naming(Ir, Res, V0) ->
    V = prepare(Ir, Res, V0),
    lists:append([naming1(E, V) || E <- visit(Ir)]).

naming1(Elem, V) ->
    Key = elem_key(Elem),
    case style(Key, V) >= 2024 of
        false -> [];
        true -> naming2(Elem, style(Key, V), V)
    end.

naming2({file, Ir}, _Style, V) ->
    case maps:get(package, Ir, <<>>) of
        <<>> -> [];
        Pkg -> style_err(lower_snake(Pkg), ["Package name ", Pkg], loc(V, file, name), V)
    end;
naming2({message, Full, #{name := N}, _}, _, V) ->
    style_err(title(N), ["Message name ", N], loc(V, Full, {name, message}), V);
naming2({enum, Full, _, #{name := N}}, _, V) ->
    style_err(title(N), ["Enum name ", N], loc(V, Full, {name, enum}), V);
naming2({enum_value, Full, _, #{name := N}}, _, V) ->
    style_err(upper_snake(N), ["Enum value name ", N], loc(V, Full, {name, enum_value}), V);
naming2({service, Full, #{name := N}}, _, V) ->
    style_err(title(N), ["Service name ", N], loc(V, Full, {name, service}), V);
naming2({method, Full, #{name := N}}, _, V) ->
    style_err(title(N), ["Method name ", N], loc(V, Full, {name, method}), V);
naming2({oneof, _Full, Msg, #{name := N}, _}, Style, V) ->
    Pos = none,
    style_err(lower_snake(N), ["Oneof name ", N], Pos, V)
        ++ collision(Style, N, Msg, ["Oneof name ", N], Pos, V);
naming2({field, Full, Containing, #{name := N}, _}, Style, V) ->
    Pos = loc(V, Full, {name, field}),
    style_err(lower_snake(N), ["Field name ", N], Pos, V)
        ++ collision(Style, N, Containing, ["Field name ", N], Pos, V);
naming2(_, _, _V) ->
    [].

style_err(ok, _What, _Pos, _V) -> [];
style_err({error, Why}, What, Pos, V) -> [err(V, Pos, [What, " ", Why, ?NAMING_OPT_OUT])].

collision(Style, _N, _Msg, _What, _Pos, _V) when Style < 2026 -> [];
collision(_Style, N, Msg, What, Pos, V) ->
    Names = case find_msg(Msg, V) of
                {ok, _, M, _} -> [FN || #{name := FN} <- maps:get(field, M)]
                                     ++ [ON || #{name := ON} <- maps:get(oneof_decl, M)];
                error -> []
            end,
    case non_collision(N, Names) of
        ok -> [];
        {error, Why} -> [err(V, Pos, [What, " ", Why, ?COLLISION_OPT_OUT])]
    end.

non_collision(<<"descriptor">>, _Names) ->
    {error, "should not be named descriptor. This can cause collisions in generated code."};
non_collision(N, Names) ->
    Pre = [{P, binary:part(N, byte_size(P), byte_size(N) - byte_size(P))}
           || P <- [<<"has_">>, <<"get_">>, <<"set_">>, <<"clear_">>],
              binary:longest_common_prefix([N, P]) =:= byte_size(P)],
    case [{P, B} || {P, B} <- Pre, lists:member(B, Names)] of
        [{P, B} | _] ->
            {error, ["should not begin with ", P, " if a field named ", B,
                     " exists. This can cause collisions in generated code."]};
        [] ->
            Suf = <<"_value">>,
            case byte_size(N) >= byte_size(Suf)
                andalso binary:longest_common_suffix([N, Suf]) =:= byte_size(Suf) of
                true ->
                    B = binary:part(N, 0, byte_size(N) - byte_size(Suf)),
                    case lists:member(B, Names) of
                        true -> {error, ["should not end with _value if a field named ", B,
                                         " exists. This can cause collisions in generated code."]};
                        false -> ok
                    end;
                false -> ok
            end
    end.

title(<<>>) -> {error, "is empty"};
title(<<F, _/binary>> = N) ->
    case lists:all(fun alnum/1, binary_to_list(N)) of
        false -> {error, "should be TitleCase"};
        true when F >= $A, F =< $Z -> ok;
        true -> {error, "should begin with a capital letter"}
    end.

lower_snake(<<>>) -> {error, "is empty"};
lower_snake(<<F, _/binary>> = N) ->
    Ok = fun(C) -> (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9)
                       orelse C =:= $_ orelse C =:= $. end,
    case lists:all(Ok, binary_to_list(N)) of
        false -> {error, "should be lower_snake_case"};
        true when F < $a; F > $z -> {error, "should begin with a lower case letter"};
        true ->
            case bad_underscores(N) of
                true -> {error, "contains style violating underscores"};
                false -> ok
            end
    end.

upper_snake(<<>>) -> {error, "is empty"};
upper_snake(<<F, _/binary>> = N) ->
    Ok = fun(C) -> (C >= $A andalso C =< $Z) orelse (C >= $0 andalso C =< $9) orelse C =:= $_ end,
    case lists:all(Ok, binary_to_list(N)) of
        false -> {error, "should be UPPER_SNAKE_CASE"};
        true when F < $A; F > $Z -> {error, "should begin with an upper case letter"};
        true ->
            case bad_underscores(N) of
                true -> {error, "contains style violating underscores"};
                false -> ok
            end
    end.

bad_underscores(N) ->
    binary:first(N) =:= $_ orelse binary:last(N) =:= $_ orelse
        lists:any(fun({$_, C}) -> not alpha(C); (_) -> false end,
                  lists:zip(lists:droplast(binary_to_list(N)), tl(binary_to_list(N)))).

alpha(C) -> (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z).
alnum(C) -> alpha(C) orelse (C >= $0 andalso C =< $9).

style(Key, V) ->
    case feature(Key, enforce_naming_style, V) of
        'STYLE2024' -> 2024;
        'STYLE2026' -> 2026;
        _ -> 0
    end.

%%====================================================================
%% 规模上限
%%====================================================================

-doc "protoc `ValidateProtoLimits`（`enforce_proto_limits` 不是 LEGACY_NO_EXPLICIT_LIMITS 时）。".
-spec limits(map(), map(), map()) -> [bpc_diag:diag()].
limits(Ir, Res, V0) ->
    V = prepare(Ir, Res, V0),
    lists:append([limits1(E, V) || E <- visit(Ir),
                                   feature(elem_key(E), enforce_proto_limits, V)
                                       =/= 'LEGACY_NO_EXPLICIT_LIMITS']).

limits1({message, Full, #{name := N} = M, _}, V) ->
    Pos = loc(V, Full, {name, message}),
    Real = [O || {I, O} <- indexed(maps:get(oneof_decl, M)), not synthetic_oneof(I, M)],
    [err(V, Pos, ["Message name ", N, " should not contain more than 1500 fields", ?LIMITS_OPT_OUT])
     || length(maps:get(field, M)) > 1500]
        ++ [err(V, Pos, ["Message name ", N, " should not contain more than 1000 oneofs",
                         ?LIMITS_OPT_OUT])
            || length(Real) > 1000];
limits1({oneof, _Full, Msg, #{name := N}, I}, V) ->
    {ok, _, M, _} = find_msg(Msg, V),
    Count = length([F || #{oneof_index := OI} = F <- maps:get(field, M), OI =:= I]),
    [err(V, none, ["Oneof name ", N, " should not contain more than 1200 fields", ?LIMITS_OPT_OUT])
     || Count > 1200];
limits1({enum, Full, _, #{name := N} = E}, V) ->
    [err(V, loc(V, Full, {name, enum}), ["Enum name ", N, " should not contain more than 1700 values",
                                         ?LIMITS_OPT_OUT])
     || length(maps:get(value, E)) > 1700];
limits1(_, _V) ->
    [].

synthetic_oneof(I, M) ->
    lists:any(fun(#{oneof_index := OI} = F) -> OI =:= I andalso maps:get(proto3_optional, F, false);
                 (_) -> false
              end, maps:get(field, M)).

%%====================================================================
%% 可见性规则（protoc SymbolChecker）
%%====================================================================

-doc "STRICT 缺省可见性下，嵌套的消息 / 枚举不能显式 `export`。".
-spec visibility(map(), map(), map()) -> [bpc_diag:diag()].
visibility(Ir, Res, V0) ->
    V = prepare(Ir, Res, V0),
    Elems = visit(Ir),
    Strict = fun(Full) -> feature(Full, default_symbol_visibility, V) =:= 'STRICT' end,
    Msgs = [err(V, none, ["\"", Full, "\" is a nested message and cannot be `export` with STRICT "
                          "default_symbol_visibility. It must be moved to top-level, ideally in "
                          "its own file in order to be `export`."])
            || {message, Full, M, true} <- Elems,
               maps:get(visibility, M, undefined) =:= 'VISIBILITY_EXPORT', Strict(Full)],
    Enums = [err(V, none, ["\"", Full, "\" is a nested enum and cannot be marked `export` with "
                           "STRICT default_symbol_visibility. It must be moved to top-level, ideally "
                           "in its own file in order to be `export`. For C++ namespacing of enums in "
                           "a messages use: `local message <OuterNamespace> { export enum ", Full,
                           " {...} reserved 1 to max; }`"])
             || {enum, Full, Scope, E} <- Elems, Scope =/= maps:get(package, Ir, <<>>),
                is_nested_enum(Scope, V),
                not namespaced_enum(E, Scope, V),
                maps:get(visibility, E, undefined) =:= 'VISIBILITY_EXPORT', Strict(Full)],
    Msgs ++ Enums.

is_nested_enum(Scope, V) ->
    case find_msg(Scope, V) of
        {ok, _, _, _} -> true;
        error -> false
    end.

namespaced_enum(E, Container, V) ->
    FileVis = feature(file, default_symbol_visibility, V),
    DefaultLocal = FileVis =:= 'STRICT' orelse FileVis =:= 'LOCAL_ALL',
    Exported = not DefaultLocal orelse maps:get(visibility, E, undefined) =:= 'VISIBILITY_EXPORT',
    Exported andalso
        case find_msg(Container, V) of
            {ok, _, CM, false} ->
                CVis = maps:get(visibility, CM, 'VISIBILITY_UNSET'),
                Local = CVis =:= 'VISIBILITY_LOCAL' orelse (CVis =:= 'VISIBILITY_UNSET' andalso DefaultLocal),
                Local andalso maps:get(reserved_range, CM) =:= [#{start => 1, 'end' => ?MAX_NUMBER + 1}];
            _ -> false
        end.

%%====================================================================
%% 公用
%%====================================================================

%% 预先建好消息 / 枚举的全局索引（本文件 + 之前构建成功的文件）
prepare(Ir, Res, V) ->
    case maps:is_key(msgs, V) of
        true -> V;
        false ->
            File = maps:get(file, V),
            Irs = (maps:get(irs, V))#{File => Ir},
            {Msgs, Enums} = maps:fold(fun(F, FIr, Acc) -> index_file(F, FIr, Acc) end, {#{}, #{}}, Irs),
            V#{ir => Ir, res => Res, msgs => Msgs, enums => Enums, irs => Irs,
               all_res => (maps:get(resolved, V))#{File => Res}}
    end.

index_file(F, Ir, Acc) ->
    Pkg = maps:get(package, Ir, <<>>),
    Acc1 = lists:foldl(fun(M, A) -> index_msg(F, M, Pkg, false, A) end, Acc,
                       maps:get(message_type, Ir, [])),
    lists:foldl(fun(#{name := N} = E, {Ms, Es}) -> {Ms, Es#{join(Pkg, N) => {F, E}}} end,
                Acc1, maps:get(enum_type, Ir, [])).

index_msg(F, #{name := N} = M, Scope, Nested, {Ms, Es}) ->
    Full = join(Scope, N),
    Es2 = lists:foldl(fun(#{name := EN} = E, A) -> A#{join(Full, EN) => {F, E}} end, Es,
                      maps:get(enum_type, M, [])),
    lists:foldl(fun(Sub, A) -> index_msg(F, Sub, Full, true, A) end,
                {Ms#{Full => {F, M, Nested}}, Es2}, maps:get(nested_type, M, [])).

find_msg(Full, #{msgs := Msgs}) ->
    case maps:find(Full, Msgs) of
        {ok, {F, M, Nested}} -> {ok, F, M, Nested};
        error -> error
    end;
find_msg(_Full, _V) ->
    error.

find_enum(Full, #{enums := Enums}) ->
    case maps:find(Full, Enums) of
        {ok, {_F, E}} -> {ok, E};
        error -> error
    end.

file_ir(File, #{irs := Irs}) -> maps:get(File, Irs).

%% 元素的特性解析结果（本文件或之前的文件）
res(Key, #{res := Res}) -> maps:get(Key, Res, #{}).

feature(Key, Name, #{res := Res} = V) ->
    case maps:find(Key, Res) of
        {ok, #{features := #{Name := Val}}} -> Val;
        _ ->
            case lookup_res(Key, V) of
                #{features := #{Name := Val}} -> Val;
                _ -> maps:get(Name, maps:get(features, maps:get(file, Res, #{}), #{}), undefined)
            end
    end.

lookup_res(Key, #{all_res := All}) ->
    maps:fold(fun(_F, R, undefined) -> maps:get(Key, R, undefined);
                 (_F, _R, Found) -> Found
              end, undefined, All).

closed_enum(Enum, V) -> feature(Enum, enum_type, V) =:= 'CLOSED'.

elem_key({file, _}) -> file;
elem_key({message, Full, _, _}) -> Full;
elem_key({enum, Full, _, _}) -> Full;
elem_key({enum_value, Full, _, _}) -> Full;
elem_key({oneof, Full, _, _, _}) -> Full;
elem_key({field, Full, _, _, _}) -> Full;
elem_key({ext_range, Msg, _, _}) -> Msg;
elem_key({service, Full, _}) -> Full;
elem_key({method, Full, _}) -> Full.

edition(#{ir := Ir}) -> bpc_features:edition(Ir).

legacy(V) -> lists:member(edition(V), ['EDITION_PROTO2', 'EDITION_PROTO3']).

edition_at_least(E, V) -> ed(edition(V), V) >= ed(E, V).

required(Full, F, V) ->
    maps:get(label, F) =:= 'LABEL_REQUIRED' orelse maps:get(is_required, res(Full, V), false).

enum_type(#{type := 'TYPE_ENUM', type_name := <<$., E/binary>>}) -> {ok, E};
enum_type(_) -> error.

message_typed(F) ->
    lists:member(maps:get(type, F, undefined), ['TYPE_MESSAGE', 'TYPE_GROUP']).

is_map_field(#{type := 'TYPE_MESSAGE', type_name := <<$., T/binary>>}, V) ->
    case find_msg(T, V) of
        {ok, _, M, _} -> map_entry(M);
        error -> false
    end;
is_map_field(_, _V) ->
    false.

string_map(F, V) ->
    case is_map_field(F, V) of
        true ->
            <<$., T/binary>> = maps:get(type_name, F),
            {ok, _, M, _} = find_msg(T, V),
            lists:any(fun(#{type := Ty}) -> Ty =:= 'TYPE_STRING'; (_) -> false end,
                      maps:get(field, M));
        false -> false
    end.

packable(F) ->
    maps:get(label, F) =:= 'LABEL_REPEATED' andalso
        not lists:member(maps:get(type, F, undefined),
                         ['TYPE_STRING', 'TYPE_BYTES', 'TYPE_MESSAGE', 'TYPE_GROUP', undefined]).

map_entry(M) -> maps:get(map_entry, opts(M), false) =:= true.

message_set(M) -> maps:get(message_set_wire_format, opts(M), false) =:= true.

lite(Ir) -> maps:get(optimize_for, opts(Ir), undefined) =:= 'LITE_RUNTIME'.

opts(D) ->
    case maps:get(options, D, #{}) of
        O when is_map(O) -> O;
        _ -> #{}
    end.

loc(#{locs := L}, Elem, Kind) -> bpc_locs:get(Elem, Kind, L).

err(#{file := F}, Pos, Msg) -> bpc_diag:error(F, Pos, Msg).
warn(#{file := F}, Pos, Msg) -> bpc_diag:warning(F, Pos, Msg).

indexed(L) -> lists:zip(lists:seq(0, length(L) - 1), L).

int(I) -> integer_to_binary(I).

parent_of(Full) ->
    case binary:matches(Full, <<".">>) of
        [] -> <<>>;
        Ms -> {P, _} = lists:last(Ms), binary:part(Full, 0, P)
    end.

join(<<>>, N) -> N;
join(S, N) -> <<S/binary, $., N/binary>>.
