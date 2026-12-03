-module(bpc_features).
-moduledoc """
特性解析（M3-05），照 protoc 的 FeatureResolver 与 DescriptorBuilder::ResolveFeatures。

- **缺省值**不手写：读 descriptor.proto 里 `FeatureSet` 每个字段的 `edition_defaults`
  （已经过 `bpc_options` 解释），取不晚于文件 edition 的最后一项；自定义特性
  （`FeatureSet` 的扩展，例如 `pb.cpp`）同样从其消息类型的字段上读。
- **proto2 / proto3**：文件 edition 记作 `EDITION_PROTO2` / `EDITION_PROTO3`，字段上的写法
  换算成等价特性（required → LEGACY_REQUIRED、group → DELIMITED、`packed`；任何 edition
  下 `ctype = CORD` → `pb.cpp.string_type = CORD`）。这些文件里显式写 `features` 报错。
- **继承**：file → message → field / oneof（oneof 成员从 oneof 继承）→ 嵌套类型；
  扩展从声明它的作用域继承；enum → value；service → method。

解析结果是平铺的 map：标准特性键是原子（`field_presence`），自定义特性键是
`{ExtFullName, Field}`（`{<<"pb.cpp">>, string_type}`）；值是枚举原子或布尔。

另做两项校验：合并后的枚举特性不能是 `*_UNKNOWN`；特性 / 选项的生命周期
（`feature_support` 的 introduced / deprecated / removed，含枚举值上的）。
""".

-export([new/2, resolve/3, edition/1, edition_number/2, defaults/2, lifetimes/3]).

-export_type([ctx/0, features/0, resolved/0]).

-type features() :: #{atom() | {binary(), atom()} => atom() | boolean()}.
-type resolved() :: #{file | binary() => map()}.
-type ctx() :: #{index := bpc_options:index(), irs := #{binary() => map()},
                 editions := #{atom() => integer()}, cache := map()}.

-define(FS, <<"google.protobuf.FeatureSet">>).

%%====================================================================
%% 上下文与缺省值
%%====================================================================

-doc "`Irs` 是已经解释过选项的文件 IR（至少含 descriptor.proto 与特性扩展所在文件）。".
-spec new(bpc_options:index(), #{binary() => map()}) -> ctx().
new(Index, Irs) ->
    #{by_name := ByName} = maps:get(<<"google.protobuf.Edition">>, maps:get(enums, Index)),
    #{index => Index, irs => Irs,
      editions => maps:from_list([{binary_to_atom(N), V} || N := V <- ByName]),
      cache => #{}}.

-doc "文件的 edition 原子。".
-spec edition(map()) -> atom().
edition(#{syntax := <<"editions">>, edition := E}) -> E;
edition(#{syntax := <<"proto3">>}) -> 'EDITION_PROTO3';
edition(_) -> 'EDITION_PROTO2'.

-spec edition_number(atom(), ctx()) -> integer().
edition_number(E, #{editions := Eds}) -> maps:get(E, Eds).

legacy(E) -> E =:= 'EDITION_PROTO2' orelse E =:= 'EDITION_PROTO3'.

-doc "某个 edition 的特性缺省值（含全部已知的自定义特性扩展）。".
-spec defaults(atom(), ctx()) -> features().
defaults(Edition, Ctx) ->
    N = edition_number(Edition, Ctx),
    Std = field_defaults(?FS, N, fun(F) -> F end, Ctx),
    Exts = [X || X <- maps:values(maps:get(exts, maps:get(index, Ctx))),
                 maps:get(containing, X) =:= ?FS, maps:get(kind, X) =:= message],
    lists:foldl(fun(#{full_name := XF, type_name := T}, Acc) ->
                        case message_ir(T, Ctx) of
                            {ok, _} -> maps:merge(Acc, field_defaults(T, N, fun(F) -> {XF, F} end, Ctx));
                            error -> Acc
                        end
                end, Std, Exts).

field_defaults(MsgName, N, KeyFun, Ctx) ->
    case message_ir(MsgName, Ctx) of
        error -> #{};
        {ok, Msg} ->
            maps:from_list(
              [{KeyFun(binary_to_atom(FN)), parse_default(F, V)}
               || #{name := FN} = F <- maps:get(field, Msg, []),
                  V <- [default_for(F, N, Ctx)], V =/= undefined])
    end.

default_for(#{options := #{edition_defaults := Ds}}, N, Ctx) ->
    Applicable = [{edition_number(E, Ctx), V} || #{edition := E, value := V} <- Ds,
                                                 edition_number(E, Ctx) =< N],
    case lists:sort(Applicable) of
        [] -> undefined;
        L -> element(2, lists:last(L))
    end;
default_for(_, _N, _Ctx) ->
    undefined.

parse_default(#{type := 'TYPE_BOOL'}, V) -> V =:= <<"true">>;
parse_default(_, V) -> binary_to_atom(V).

%%====================================================================
%% 解析
%%====================================================================

-doc """
解析一个文件里每个元素的特性。返回 `{Resolved, Diags}`；Resolved 的键是元素全名
（文件是 `file`），值是 `#{features := features()}`，字段另带帮助属性
（`has_presence`、`is_required`、`is_packed`、`requires_utf8_validation`、`is_delimited`）。
""".
-spec resolve(map(), bpc_locs:locs(), ctx()) -> {resolved(), [bpc_diag:diag()]}.
resolve(#{name := File} = Ir, Locs, Ctx) ->
    E = edition(Ir),
    St0 = #{file => File, edition => E, locs => Locs, ctx => Ctx, out => #{}, diags => []},
    Defaults = defaults(E, Ctx),
    {FileF, St1} = element_features(file, Ir, Defaults, St0, editions),
    St2 = put_res(file, #{features => FileF}, St1),
    Pkg = maps:get(package, Ir, <<>>),
    St3 = lists:foldl(fun(M, S) -> message(M, Pkg, FileF, S) end, St2,
                      maps:get(message_type, Ir, [])),
    St4 = lists:foldl(fun(En, S) -> enum(En, Pkg, FileF, S) end, St3, maps:get(enum_type, Ir, [])),
    St5 = lists:foldl(fun(X, S) -> field(X, Pkg, FileF, false, S) end, St4,
                      maps:get(extension, Ir, [])),
    St6 = lists:foldl(fun(Svc, S) -> service(Svc, Pkg, FileF, S) end, St5,
                      maps:get(service, Ir, [])),
    {maps:get(out, St6), lists:reverse(maps:get(diags, St6))}.

message(#{name := N} = M, Scope, Parent, St0) ->
    Full = join(Scope, N),
    {MF, St1} = element_features(Full, M, Parent, St0, name),
    St2 = put_res(Full, #{features => MF}, St1),
    MapEntry = maps:get(map_entry, maps:get(options, M, #{}), false),
    %% oneof 先解析，成员字段从 oneof 继承
    Oneofs = maps:get(oneof_decl, M, []),
    {OneofF, St3} = lists:foldl(
                      fun(#{name := ON} = O, {Acc, S}) ->
                              OFull = join(Full, ON),
                              {OF, S2} = element_features(OFull, O, MF, S, name),
                              {Acc ++ [OF], put_res(OFull, #{features => OF}, S2)}
                      end, {[], St2}, Oneofs),
    St4 = lists:foldl(fun(F, S) ->
                              P = case maps:find(oneof_index, F) of
                                      {ok, I} -> lists:nth(I + 1, OneofF);
                                      error -> MF
                                  end,
                              field(F, Full, P, MapEntry, S)
                      end, St3, maps:get(field, M, [])),
    St5a = lists:foldl(fun(X, S) -> field(X, Full, MF, false, S) end, St4,
                       maps:get(extension, M, [])),
    %% 扩展范围：protoc 不记录它的选项位置
    St5 = lists:foldl(fun({I, R}, S) ->
                              {_, S2} = element_features({range, Full, extensions, I}, R, MF, S,
                                                         features),
                              S2
                      end, St5a, lists:zip(lists:seq(0, length(maps:get(extension_range, M, [])) - 1),
                                           maps:get(extension_range, M, []))),
    St6 = lists:foldl(fun(Sub, S) -> message(Sub, Full, MF, S) end, St5,
                      maps:get(nested_type, M, [])),
    lists:foldl(fun(En, S) -> enum(En, Full, MF, S) end, St6, maps:get(enum_type, M, [])).

field(#{name := N} = F, Scope, Parent, InMapEntry, St0) ->
    Full = join(Scope, N),
    {FF, St1} = element_features(Full, F, Parent, St0, name),
    put_res(Full, (helpers(F, FF, InMapEntry, St1))#{features => FF}, St1).

enum(#{name := N} = E, Scope, Parent, St0) ->
    Full = join(Scope, N),
    {EF, St1} = element_features(Full, E, Parent, St0, name),
    St2 = put_res(Full, #{features => EF}, St1),
    lists:foldl(fun(#{name := V} = Val, S) ->
                        VFull = join(Scope, V),
                        {VF, S2} = element_features(VFull, Val, EF, S, name),
                        put_res(VFull, #{features => VF}, S2)
                end, St2, maps:get(value, E, [])).

service(#{name := N} = Svc, Scope, Parent, St0) ->
    Full = join(Scope, N),
    {SF, St1} = element_features(Full, Svc, Parent, St0, name),
    St2 = put_res(Full, #{features => SF}, St1),
    lists:foldl(fun(#{name := M} = Mth, S) ->
                        MFull = join(Full, M),
                        {MF, S2} = element_features(MFull, Mth, SF, S, name),
                        put_res(MFull, #{features => MF}, S2)
                end, St2, maps:get(method, Svc, [])).

%% 本级显式特性 ⊕ legacy 换算，合并到父级上
element_features(Key, Desc, Parent, St, LocKind) ->
    #{edition := E, ctx := Ctx} = St,
    Opts = maps:get(options, Desc, #{}),
    Explicit = explicit(Opts, Ctx),
    St1 = case legacy(E) andalso map_size(Explicit) > 0 of
              true -> err(St, Key, LocKind, "Features are only valid under editions.");
              false -> St
          end,
    Base = maps:merge(infer_legacy(Desc, Opts, E, Explicit), Explicit),
    Merged = maps:merge(Parent, Base),
    {Merged, check_known(Key, LocKind, Merged, St1)}.

%% 选项里显式写的特性（含自定义特性扩展）
explicit(#{features := FS}, Ctx) ->
    Index = maps:get(index, Ctx),
    Std = maps:remove('$unknowns', FS),
    Custom = lists:foldl(
               fun({length_delimited, Num, Bin}, Acc) ->
                       case maps:find({?FS, Num}, maps:get(ext_by_num, Index)) of
                           {ok, #{full_name := XF, kind := message, type_name := T}} ->
                               Sub = maps:remove('$unknowns',
                                                 bpc_options:decode_message(T, Bin, Index)),
                               maps:merge(Acc, maps:from_list([{{XF, K}, V} || K := V <- Sub,
                                                                              not is_list(V)]));
                           _ -> Acc
                       end;
                  (_, Acc) -> Acc
               end, #{}, maps:get('$unknowns', FS, [])),
    maps:merge(Std, Custom);
explicit(_, _Ctx) ->
    #{}.

infer_legacy(Desc, Opts, E, Explicit) ->
    Cord = case {maps:get(ctype, Opts, undefined), maps:is_key({<<"pb.cpp">>, string_type}, Explicit)} of
               {'CORD', false} -> #{{<<"pb.cpp">>, string_type} => 'CORD'};
               _ -> #{}
           end,
    case legacy(E) andalso maps:is_key(number, Desc) andalso maps:is_key(label, Desc) of
        false -> Cord;
        true ->
            L1 = case maps:get(label, Desc) of
                     'LABEL_REQUIRED' -> Cord#{field_presence => 'LEGACY_REQUIRED'};
                     _ -> Cord
                 end,
            L2 = case maps:get(type, Desc, undefined) of
                     'TYPE_GROUP' -> L1#{message_encoding => 'DELIMITED'};
                     _ -> L1
                 end,
            case {maps:get(packed, Opts, undefined), E} of
                {true, _} -> L2#{repeated_field_encoding => 'PACKED'};
                {false, 'EDITION_PROTO3'} -> L2#{repeated_field_encoding => 'EXPANDED'};
                _ -> L2
            end
    end.

%% protoc ValidateMergedFeatures：枚举特性不能落在 *_UNKNOWN
check_known(Key, LocKind, Merged, St) ->
    Bad = [{K, V} || K := V <- Merged, is_atom(K), is_atom(V),
                     lists:suffix("_UNKNOWN", atom_to_list(V))],
    case lists:sort(Bad) of
        [] -> St;
        [{K, V} | _] ->
            err(St, Key, LocKind, io_lib:format("Feature field `~s` must resolve to a known value, "
                                                "found ~s", [K, V]))
    end.

%% 字段的帮助属性（implementation.md 的 helper）
helpers(F, FF, InMapEntry, _St) ->
    Type = maps:get(type, F, undefined),
    Repeated = maps:get(label, F) =:= 'LABEL_REPEATED',
    IsMsg = Type =:= 'TYPE_MESSAGE' orelse Type =:= 'TYPE_GROUP',
    Presence = maps:get(field_presence, FF, 'EXPLICIT'),
    HasPresence = (not Repeated) andalso
        (IsMsg orelse maps:is_key(extendee, F) orelse maps:is_key(oneof_index, F)
         orelse Presence =/= 'IMPLICIT'),
    Packable = Type =/= undefined andalso not IsMsg andalso Type =/= 'TYPE_STRING'
        andalso Type =/= 'TYPE_BYTES',
    #{has_presence => HasPresence,
      is_required => Presence =:= 'LEGACY_REQUIRED' orelse maps:get(label, F) =:= 'LABEL_REQUIRED',
      is_packed => Repeated andalso Packable
          andalso maps:get(repeated_field_encoding, FF, 'EXPANDED') =:= 'PACKED',
      requires_utf8_validation => Type =:= 'TYPE_STRING'
          andalso maps:get(utf8_validation, FF, 'NONE') =:= 'VERIFY',
      is_delimited => Type =:= 'TYPE_GROUP'
          orelse (Type =:= 'TYPE_MESSAGE' andalso not InMapEntry
                  andalso maps:get(message_encoding, FF, 'LENGTH_PREFIXED') =:= 'DELIMITED')}.

%%====================================================================
%% 生命周期（protoc FeatureResolver::ValidateFeatureLifetimes）
%%====================================================================

-doc """
检查一个文件里所有元素的选项（含 features）用到的字段与枚举值的 `feature_support`。
返回诊断（错误与警告）。
""".
-spec lifetimes(map(), bpc_locs:locs(), ctx()) -> [bpc_diag:diag()].
lifetimes(#{name := File} = Ir, Locs, Ctx) ->
    E = edition(Ir),
    N = edition_number(E, Ctx),
    Elems = elements(Ir),
    lists:append(
      [[diag(Sev, File, bpc_locs:get(Key, name, Locs), Msg)
        || {Sev, Msg} <- check_message(OptMsg, Opts, N, Ctx)]
       || {Key, OptMsg, #{} = Opts} <- Elems, map_size(maps:without([uninterpreted_option], Opts)) > 0]).

%% 遍历一条已解释的选项消息：已设置的字段、枚举值、子消息、扩展
check_message(MsgName, Map, N, Ctx) ->
    case message_ir(MsgName, Ctx) of
        error -> [];
        {ok, Msg} ->
            Fields = maps:from_list([{binary_to_atom(FN), F} || #{name := FN} = F <- maps:get(field, Msg, [])]),
            Known = lists:append(
                      [check_field(maps:get(K, Fields), MsgName, V, N, Ctx)
                       || K := V <- Map, K =/= '$unknowns', maps:is_key(K, Fields), V =/= []]),
            Known ++ check_unknowns(MsgName, maps:get('$unknowns', Map, []), N, Ctx)
    end.

check_field(F, MsgName, V, N, Ctx) ->
    Full = join(MsgName, maps:get(name, F)),
    Own = support(F, Full, N, Ctx),
    Vals = case V of L when is_list(L) -> L; _ -> [V] end,
    Own ++ lists:append([check_value(F, X, N, Ctx) || X <- Vals]).

check_value(#{type := 'TYPE_ENUM', type_name := <<$., EnumName/binary>>}, V, N, Ctx) when is_atom(V) ->
    case enum_value_ir(EnumName, atom_to_binary(V), Ctx) of
        {ok, EV} -> support(EV, join(parent(EnumName), atom_to_binary(V)), N, Ctx);
        error -> []
    end;
check_value(#{type := T, type_name := <<$., Sub/binary>>}, V, N, Ctx)
  when (T =:= 'TYPE_MESSAGE' orelse T =:= 'TYPE_GROUP'), is_map(V) ->
    check_message(Sub, V, N, Ctx);
check_value(_, _, _, _) ->
    [].

check_unknowns(MsgName, Unknowns, N, Ctx) ->
    Index = maps:get(index, Ctx),
    lists:append(
      [case maps:find({MsgName, Num}, maps:get(ext_by_num, Index)) of
           {ok, #{full_name := XF} = X} ->
               case ext_ir(XF, Ctx) of
                   {ok, XIr} ->
                       Own = support(XIr, XF, N, Ctx),
                       Sub = case {X, U} of
                                 {#{kind := message, type_name := T}, {length_delimited, _, Bin}} ->
                                     check_message(T, bpc_options:decode_message(T, Bin, Index), N,
                                                   Ctx);
                                 {#{kind := enum, type_name := T}, {varint, _, Int}} ->
                                     case enum_value_by_number(T, Int, Ctx) of
                                         {ok, #{name := VN} = EV} ->
                                             support(EV, join(parent(T), VN), N, Ctx);
                                         error -> []
                                     end;
                                 _ -> []
                             end,
                       Own ++ Sub;
                   error -> []
               end;
           error -> []
       end || U <- Unknowns, Num <- [element(2, U)]]).

support(#{options := #{feature_support := FS}}, Full, N, Ctx) ->
    Ed = fun(K) -> maps:get(K, FS, undefined) end,
    Num = fun(undefined) -> undefined; (A) -> edition_number(A, Ctx) end,
    Intro = Num(Ed(edition_introduced)),
    Removed = Num(Ed(edition_removed)),
    Depr = Num(Ed(edition_deprecated)),
    E1 = case Intro =/= undefined andalso N < Intro of
             true -> [{error, io_lib:format("~ts wasn't introduced until edition ~s and can't be "
                                            "used in edition ~s",
                                            [Full, short_edition(Ed(edition_introduced)),
                                             short_edition_n(N, Ctx)])}];
             false -> []
         end,
    E2 = case Removed =/= undefined andalso N >= Removed of
             true ->
                 Suffix = case maps:find(removal_error, FS) of
                              {ok, R} -> [": ", R];
                              error -> ""
                          end,
                 [{error, io_lib:format("~ts has been removed in edition ~s~ts",
                                        [Full, short_edition(Ed(edition_removed)), Suffix])}];
             false when Depr =/= undefined, N >= Depr ->
                 [{warning, io_lib:format("~ts has been deprecated in edition ~s: ~ts",
                                          [Full, short_edition(Ed(edition_deprecated)),
                                           maps:get(deprecation_warning, FS, <<>>)])}];
             false -> []
         end,
    E1 ++ E2;
support(_, _Full, _N, _Ctx) ->
    [].

%% protoc 打印 edition 时去掉 EDITION_ 前缀（ShortEditionName）
short_edition(A) ->
    "EDITION_" ++ S = atom_to_list(A), S.

short_edition_n(N, #{editions := Eds}) ->
    [A | _] = [E || E := V <- Eds, V =:= N],
    short_edition(A).

%% 每个带选项的元素：{位置键, 选项消息名, 选项 map}
elements(#{options := O} = Ir) ->
    [{file, <<"google.protobuf.FileOptions">>, O} | elements_body(Ir)];
elements(Ir) ->
    elements_body(Ir).

elements_body(Ir) ->
    Pkg = maps:get(package, Ir, <<>>),
    lists:append([msg_elems(M, Pkg) || M <- maps:get(message_type, Ir, [])])
        ++ lists:append([enum_elems(E, Pkg) || E <- maps:get(enum_type, Ir, [])])
        ++ [{join(Pkg, N), <<"google.protobuf.FieldOptions">>, O}
            || #{name := N, options := O} <- maps:get(extension, Ir, [])]
        ++ lists:append([svc_elems(S, Pkg) || S <- maps:get(service, Ir, [])]).

msg_elems(#{name := N} = M, Scope) ->
    Full = join(Scope, N),
    opt(Full, <<"google.protobuf.MessageOptions">>, M)
        ++ lists:append([opt(join(Full, FN), <<"google.protobuf.FieldOptions">>, F)
                         || #{name := FN} = F <- maps:get(field, M, []) ++ maps:get(extension, M, [])])
        ++ lists:append([opt(join(Full, ON), <<"google.protobuf.OneofOptions">>, O)
                         || #{name := ON} = O <- maps:get(oneof_decl, M, [])])
        ++ lists:append([opt(Full, <<"google.protobuf.ExtensionRangeOptions">>, R)
                         || R <- maps:get(extension_range, M, [])])
        ++ lists:append([msg_elems(S, Full) || S <- maps:get(nested_type, M, [])])
        ++ lists:append([enum_elems(E, Full) || E <- maps:get(enum_type, M, [])]).

enum_elems(#{name := N} = E, Scope) ->
    Full = join(Scope, N),
    opt(Full, <<"google.protobuf.EnumOptions">>, E)
        ++ lists:append([opt(join(Scope, V), <<"google.protobuf.EnumValueOptions">>, Val)
                         || #{name := V} = Val <- maps:get(value, E, [])]).

svc_elems(#{name := N} = S, Scope) ->
    Full = join(Scope, N),
    opt(Full, <<"google.protobuf.ServiceOptions">>, S)
        ++ lists:append([opt(join(Full, M), <<"google.protobuf.MethodOptions">>, Mth)
                         || #{name := M} = Mth <- maps:get(method, S, [])]).

opt(Key, OptMsg, #{options := O}) -> [{Key, OptMsg, O}];
opt(_, _, _) -> [].

%%====================================================================
%% 在已解释的 IR 里找定义
%%====================================================================

message_ir(Full, Ctx) ->
    #{index := Index, irs := Irs} = Ctx,
    case maps:find(Full, maps:get(msgs, Index)) of
        {ok, #{file := File}} ->
            case maps:find(File, Irs) of
                {ok, Ir} -> find_path(Full, Ir, message_type, nested_type);
                error -> error
            end;
        error -> error
    end.

enum_value_by_number(EnumName, Num, Ctx) ->
    #{index := Index, irs := Irs} = Ctx,
    case maps:find(EnumName, maps:get(enums, Index)) of
        {ok, #{file := File}} ->
            case maps:find(File, Irs) of
                {ok, Ir} ->
                    case find_enum(EnumName, Ir) of
                        {ok, E} ->
                            %% 32 位有符号：负数在线上是 64 位补码
                            N = case Num >= 1 bsl 63 of true -> Num - (1 bsl 64); false -> Num end,
                            case [X || #{number := XN} = X <- maps:get(value, E, []), XN =:= N] of
                                [X | _] -> {ok, X};
                                [] -> error
                            end;
                        error -> error
                    end;
                error -> error
            end;
        error -> error
    end.

enum_value_ir(EnumName, V, Ctx) ->
    #{index := Index, irs := Irs} = Ctx,
    case maps:find(EnumName, maps:get(enums, Index)) of
        {ok, #{file := File}} ->
            case maps:find(File, Irs) of
                {ok, Ir} ->
                    case find_enum(EnumName, Ir) of
                        {ok, E} ->
                            case [X || #{name := N} = X <- maps:get(value, E, []), N =:= V] of
                                [X | _] -> {ok, X};
                                [] -> error
                            end;
                        error -> error
                    end;
                error -> error
            end;
        error -> error
    end.

ext_ir(XF, Ctx) ->
    #{index := Index, irs := Irs} = Ctx,
    #{file := File} = maps:get(XF, maps:get(exts, Index)),
    case maps:find(File, Irs) of
        {ok, Ir} ->
            Scope = parent(XF), Name = short(XF),
            Pkg = maps:get(package, Ir, <<>>),
            Candidates = case Scope =:= Pkg of
                             true -> maps:get(extension, Ir, []);
                             false ->
                                 case find_path(Scope, Ir, message_type, nested_type) of
                                     {ok, M} -> maps:get(extension, M, []);
                                     error -> []
                                 end
                         end,
            case [X || #{name := N} = X <- Candidates, N =:= Name] of
                [X | _] -> {ok, X};
                [] -> error
            end;
        error -> error
    end.

find_enum(Full, Ir) ->
    Scope = parent(Full), Name = short(Full),
    Pkg = maps:get(package, Ir, <<>>),
    Enums = case Scope =:= Pkg of
                true -> maps:get(enum_type, Ir, []);
                false ->
                    case find_path(Scope, Ir, message_type, nested_type) of
                        {ok, M} -> maps:get(enum_type, M, []);
                        error -> []
                    end
            end,
    case [E || #{name := N} = E <- Enums, N =:= Name] of
        [E | _] -> {ok, E};
        [] -> error
    end.

find_path(Full, Ir, TopKey, NestedKey) ->
    Pkg = maps:get(package, Ir, <<>>),
    Rel = case Pkg of
              <<>> -> Full;
              _ ->
                  PS = byte_size(Pkg),
                  case Full of
                      <<Pkg:PS/binary, $., R/binary>> -> R;
                      _ -> <<>>
                  end
          end,
    case Rel of
        <<>> -> error;
        _ -> walk_path(binary:split(Rel, <<".">>, [global]), maps:get(TopKey, Ir, []), NestedKey)
    end.

walk_path([Name], List, _K) ->
    case [M || #{name := N} = M <- List, N =:= Name] of
        [M | _] -> {ok, M};
        [] -> error
    end;
walk_path([Name | Rest], List, K) ->
    case [M || #{name := N} = M <- List, N =:= Name] of
        [M | _] -> walk_path(Rest, maps:get(K, M, []), K);
        [] -> error
    end.

%%====================================================================

put_res(Key, V, #{out := Out} = St) -> St#{out := Out#{Key => V}}.

err(#{file := File, locs := Locs, diags := Ds} = St, Key, Kind, Msg) ->
    St#{diags := [bpc_diag:error(File, bpc_locs:get(Key, Kind, Locs), Msg) | Ds]}.

diag(error, File, Pos, Msg) -> bpc_diag:error(File, Pos, Msg);
diag(warning, File, Pos, Msg) -> bpc_diag:warning(File, Pos, Msg).

short(Full) -> lists:last(binary:split(Full, <<".">>, [global])).

parent(Full) ->
    case binary:matches(Full, <<".">>) of
        [] -> <<>>;
        Ms -> {P, _} = lists:last(Ms), binary:part(Full, 0, P)
    end.

join(<<>>, N) -> N;
join(S, N) -> <<S/binary, $., N/binary>>.
