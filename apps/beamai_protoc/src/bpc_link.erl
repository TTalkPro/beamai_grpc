-module(bpc_link).
-moduledoc """
protoc 的 cross-link 阶段（`DescriptorBuilder::CrossLinkFile`）：解析 IR 里照原样放着的
类型名、extendee、rpc 类型，补上字段的 `type`，处理具名类型字段的 default，检查字段号
重复、扩展号是否落在 extendee 的扩展范围里、类型对本文件是否可见（edition 2024 起）。

遍历顺序照 protoc：消息（先嵌套消息，再字段，再扩展）→ 文件级扩展 → 服务。某个字段
的名字解析失败时 protoc 直接 return，这个字段后面的检查（包括字段号重复）都不做。
""".

-export([run/2, ext_ranges/1]).

-define(MAX_NUMBER, 536870911).

-record(l, {file :: binary(),
            locs :: bpc_locs:locs(),
            symtab :: {bpc_symbols:table(), bpc_symbols:scope()},
            truncated :: [binary()],
            ranges :: #{binary() => [{integer(), integer()}]},
            pool_exts :: #{{binary(), integer()} => map()},
            resolved :: #{binary() => map()},
            nums = #{} :: #{{term(), integer()} => {field | extension, binary()}},
            %% 普通字段按消息实例查重（protoc 以 Descriptor 指针为键）：同名的第二个消息另给一个键
            owner :: term(),
            seen = #{} :: #{binary() => true},
            diags = [] :: [bpc_diag:diag()],
            used = [] :: [binary()]}).

-doc """
对一个文件做 cross-link。`Env`：

- `file`、`locs`、`table`、`scope`（`bpc_symbols:file_scope/2`）；
- `truncated`：build 阶段因嵌套过深丢掉了嵌套类型的消息；
- `ranges`：之前的文件里各消息的扩展范围（`ext_ranges/1` 的并集）；
- `pool_exts`：之前的文件里的扩展（`bpc_options` 索引的 `ext_by_num`）；
- `resolved`：之前的文件的特性解析结果（判断类型是否可见）。

返回 `{Ir, Diags, Used}`，Used 是查找时命中过的依赖文件。
""".
-spec run(map(), map()) -> {map(), [bpc_diag:diag()], [binary()]}.
run(Ir, Env) ->
    #{file := File, locs := Locs, table := Table, scope := Scope} = Env,
    L0 = #l{file = File, locs = Locs, symtab = {Table, Scope},
            truncated = maps:get(truncated, Env, []),
            ranges = maps:merge(maps:get(ranges, Env, #{}), ext_ranges(Ir)),
            pool_exts = maps:get(pool_exts, Env, #{}),
            resolved = maps:get(resolved, Env, #{})},
    Pkg = maps:get(package, Ir, <<>>),
    {Msgs, L1} = map_acc(fun(M, L) -> message(M, Pkg, L) end, maps:get(message_type, Ir), L0),
    {Exts, L2} = map_acc(fun(X, L) -> field(X, Pkg, undefined, L) end, maps:get(extension, Ir), L1),
    {Svcs, L3} = map_acc(fun(S, L) -> service(S, Pkg, L) end, maps:get(service, Ir), L2),
    Ir1 = Ir#{message_type := Msgs, extension := Exts, service := Svcs},
    {Ir1, lists:reverse(L3#l.diags), lists:usort(L3#l.used)}.

-doc "一个文件里每个消息的扩展范围（半开区间）。".
-spec ext_ranges(map()) -> #{binary() => [{integer(), integer()}]}.
ext_ranges(Ir) ->
    Pkg = maps:get(package, Ir, <<>>),
    lists:foldl(fun(M, Acc) -> msg_ranges(M, Pkg, Acc) end, #{}, maps:get(message_type, Ir)).

msg_ranges(#{name := N} = M, Scope, Acc0) ->
    Full = join(Scope, N),
    Acc1 = Acc0#{Full => [{S, E} || #{start := S, 'end' := E} <- maps:get(extension_range, M, [])]},
    lists:foldl(fun(Sub, Acc) -> msg_ranges(Sub, Full, Acc) end, Acc1, maps:get(nested_type, M, [])).

%%====================================================================

message(#{name := N} = M, Scope, L0) ->
    Full = join(Scope, N),
    {Nested, L1} = case lists:member(Full, L0#l.truncated) of
                       true -> {maps:get(nested_type, M), L0};
                       false -> map_acc(fun(Sub, L) -> message(Sub, Full, L) end,
                                        maps:get(nested_type, M), L0)
                   end,
    Owner = case maps:is_key(Full, L1#l.seen) of
                true -> {Full, make_ref()};
                false -> Full
            end,
    L1b = L1#l{owner = Owner, seen = (L1#l.seen)#{Full => true}},
    {Fields, L2} = map_acc(fun(F, L) -> field(F, Full, M, L) end, maps:get(field, M), L1b),
    {Exts, L3} = map_acc(fun(X, L) -> field(X, Full, undefined, L) end, maps:get(extension, M), L2),
    {M#{nested_type := Nested, field := Fields, extension := Exts}, L3}.

%% Parent：普通字段所在消息的 IR（算 "Next available field number" 用）；扩展是 undefined
field(#{name := N} = F0, Scope, Parent, L0) ->
    Full = join(Scope, N),
    try
        {F1, Containing, L1} = extendee(F0, Full, Scope, L0),
        {F2, L2} = field_type(F1, Full, L1),
        L3 = add_number(F2, Full, Containing, Parent, L2),
        {F2, L3}
    catch
        throw:{stop, L} -> {F0, L}
    end.

extendee(#{extendee := Raw} = F, Full, _Scope, L0) ->
    case lookup(Raw, Full, all, L0) of
        {error, Msgs, L1} ->
            throw({stop, errs(L1, loc(L1, Full, extendee), Msgs)});
        {ok, _ExtFull, #{kind := K}, L1} when K =/= message ->
            throw({stop, err(L1, loc(L1, Full, extendee), ["\"", Raw, "\" is not a message type."])});
        {ok, ExtFull, Sym, L1} ->
            case visible(Sym, L1) of
                {false, Why} ->
                    throw({stop, err(L1, loc(L1, Full, extendee),
                                     vis_error(Sym, "target of extend", Why, L1))});
                true ->
                    Num = maps:get(number, F),
                    InRange = lists:any(fun({S, E}) -> S =< Num andalso Num < E end,
                                        maps:get(ExtFull, L1#l.ranges, [])),
                    L2 = case InRange of
                             true -> L1;
                             false -> err(L1, loc(L1, Full, number),
                                          ["\"", ExtFull, "\" does not declare ", int(Num),
                                           " as an extension number."])
                         end,
                    {F#{extendee := <<$., ExtFull/binary>>}, ExtFull, L2}
            end
    end;
extendee(F, Full, _Scope, L) ->
    {F, parent_of(Full), L}.

field_type(#{type_name := Raw} = F, Full, L0) ->
    HasType = is_map_key(type, F),
    case lookup(Raw, Full, types, L0) of
        {error, Msgs, L1} ->
            throw({stop, errs(L1, loc(L1, Full, type), Msgs)});
        {ok, TFull, Sym, L1} ->
            case visible(Sym, L1) of
                {false, Why} ->
                    throw({stop, err(L1, loc(L1, Full, type), vis_error(Sym, "", Why, L1))});
                true -> ok
            end,
            Kind = maps:get(kind, Sym),
            F1 = case {HasType, Kind} of
                     {true, _} -> F;
                     {false, message} -> F#{type => 'TYPE_MESSAGE'};
                     {false, enum} -> F#{type => 'TYPE_ENUM'};
                     {false, _} ->
                         throw({stop, err(L1, loc(L1, Full, type), ["\"", Raw, "\" is not a type."])})
                 end,
            F2 = F1#{type_name := <<$., TFull/binary>>},
            case maps:get(type, F2) of
                T when T =:= 'TYPE_MESSAGE'; T =:= 'TYPE_GROUP' ->
                    Kind =:= message orelse
                        throw({stop, err(L1, loc(L1, Full, type),
                                         ["\"", Raw, "\" is not a message type."])}),
                    case maps:take('$default', F2) of
                        {_, F3} when T =:= 'TYPE_MESSAGE' ->
                            {F3, err(L1, loc(L1, Full, default_value),
                                     "Messages can't have default values.")};
                        {_, F3} -> {F3, L1};      % group：build 阶段已经报过
                        error -> {F2, L1}
                    end;
                'TYPE_ENUM' ->
                    Kind =:= enum orelse
                        throw({stop, err(L1, loc(L1, Full, type),
                                         ["\"", Raw, "\" is not an enum type."])}),
                    enum_default(F2, Full, TFull, L1);
                _ ->
                    {F2, err(L1, loc(L1, Full, type), "Field with primitive type has type_name.")}
            end
    end;
field_type(F, _Full, L) ->
    {F, L}.

enum_default(F, Full, EnumFull, L) ->
    case maps:take('$default', F) of
        error -> {F, L};
        {{ident, Id}, F1} ->
            {T, _} = L#l.symtab,
            Scope = parent_of(EnumFull),
            case maps:get(join(Scope, Id), T, undefined) of
                #{kind := enum_value, enum := EnumFull} ->
                    {F1#{default_value => Id}, L};
                _ ->
                    {F1, err(L, loc(L, Full, default_value),
                             ["Enum type \"", EnumFull, "\" has no value named \"", Id, "\"."])}
            end;
        {_, F1} ->
            {F1, err(L, loc(L, Full, default_value),
                     "Default value for an enum field must be an identifier.")}
    end.

%% protoc FileTables::AddFieldByNumber（只在本文件内查重）+ 全局扩展表
add_number(#{number := Num} = F, Full, Containing, Parent, L) ->
    IsExt = is_map_key(extendee, F),
    Key = case IsExt of
              true -> {Containing, Num};
              false -> {L#l.owner, Num}
          end,
    case maps:find(Key, L#l.nums) of
        {ok, {_, OtherFull}} when IsExt ->
            err(L, loc(L, Full, number),
                ["Extension number ", int(Num), " has already been used in \"", Containing,
                 "\" by extension \"", OtherFull, "\"."]);
        {ok, {_, OtherFull}} ->
            err(L, loc(L, Full, number),
                ["Field number ", int(Num), " has already been used in \"", Containing,
                 "\" by field \"", last(OtherFull), "\". ", next_available(Parent), "."]);
        error ->
            Kind = case IsExt of true -> extension; false -> field end,
            L1 = L#l{nums = (L#l.nums)#{Key => {Kind, Full}}},
            case IsExt andalso maps:find(Key, L#l.pool_exts) of
                {ok, #{full_name := OF, file := OFile}} ->
                    warn(L1, loc(L1, Full, number),
                         ["Extension number ", int(Num), " has already been used in \"", Containing,
                          "\" by extension \"", OF, "\" defined in ", OFile, "."]);
                _ -> L1
            end
    end.

next_available(Parent) ->
    Used = lists:usort([{N, N} || #{number := N} <- maps:get(field, Parent)]
                       ++ [{S, E - 1} || #{start := S, 'end' := E} <- maps:get(extension_range, Parent)]
                       ++ [{S, E - 1} || #{start := S, 'end' := E} <- maps:get(reserved_range, Parent)]),
    P = lists:foldl(fun({S, E}, {go, P0}) when S =< P0, P0 =< E -> {go, E + 1};
                       (_, {_, P0}) -> {stop, P0}
                    end, {go, 1}, Used),
    case element(2, P) of
        N when N =< ?MAX_NUMBER -> ["Next available field number is ", int(N)];
        _ -> "There are no available field numbers"
    end.

%%====================================================================

service(#{name := N} = S, Pkg, L0) ->
    Full = join(Pkg, N),
    {Ms, L1} = map_acc(fun(M, L) -> method(M, Full, L) end, maps:get(method, S), L0),
    {S#{method := Ms}, L1}.

method(#{name := N} = M0, Svc, L0) ->
    Full = join(Svc, N),
    {M1, L1} = rpc_type(input_type, M0, Full, L0),
    rpc_type(output_type, M1, Full, L1).

rpc_type(Key, M, Full, L0) ->
    Raw = maps:get(Key, M),
    case lookup(Raw, Full, all, L0) of
        {error, Msgs, L1} -> {M, errs(L1, loc(L1, Full, Key), Msgs)};
        {ok, _, #{kind := K}, L1} when K =/= message ->
            {M, err(L1, loc(L1, Full, Key), ["\"", Raw, "\" is not a message type."])};
        {ok, TFull, Sym, L1} ->
            case visible(Sym, L1) of
                {false, Why} -> {M, err(L1, loc(L1, Full, Key), vis_error(Sym, "", Why, L1))};
                true -> {M#{Key := <<$., TFull/binary>>}, L1}
            end
    end.

%%====================================================================
%% 可见性（protoc Symbol::IsVisibleFrom / GetVisibilityError）
%%====================================================================

visible(#{kind := K}, _L) when K =/= message, K =/= enum -> true;
visible(#{file := F}, #l{file = F}) -> true;
visible(#{visibility := 'VISIBILITY_EXPORT'}, _L) -> true;
visible(#{visibility := 'VISIBILITY_LOCAL'}, _L) -> {false, explicit};
visible(#{file := F, name := Full} = S, L) ->
    case default_visibility(F, Full, L) of
        'EXPORT_TOP_LEVEL' ->
            case maps:get(nested, S, false) of
                true -> {false, {default, 'EXPORT_TOP_LEVEL'}};
                false -> true
            end;
        V when V =:= 'LOCAL_ALL'; V =:= 'STRICT' -> {false, {default, V}};
        _ -> true
    end.

default_visibility(File, Full, #l{resolved = R}) ->
    case R of
        #{File := #{Full := #{features := #{default_symbol_visibility := V}}}} -> V;
        _ -> 'EXPORT_ALL'
    end.

vis_error(#{name := Full, file := F}, Usage, Why, #l{file = Self}) ->
    Reason = case Why of
                 explicit -> "It is explicitly marked 'local'";
                 {default, V} -> ["It defaulted to local from file-level 'option "
                                  "features.default_symbol_visibility = '", atom_to_binary(V), "';"]
             end,
    ["Symbol \"", Full, "\", defined in \"", F, "\" ", Usage, " is not visible from \"", Self,
     "\". ", Reason, " and cannot be accessed outside its own file"].

%%====================================================================
%% 工具
%%====================================================================

lookup(Name, RelTo, Mode, #l{symtab = Ctx, used = U} = L) ->
    {R, Touched} = bpc_symbols:lookup_t(Name, RelTo, Mode, Ctx),
    L1 = L#l{used = Touched ++ U},
    case R of
        {ok, Full, Sym} -> {ok, Full, Sym, L1};
        {error, Msgs} -> {error, Msgs, L1}
    end.

loc(#l{locs = Locs}, Elem, Kind) -> bpc_locs:get(Elem, Kind, Locs).

errs(L, Pos, Msgs) -> lists:foldl(fun(M, Acc) -> err(Acc, Pos, M) end, L, Msgs).

err(#l{file = F, diags = Ds} = L, Pos, Msg) ->
    L#l{diags = [bpc_diag:error(F, Pos, Msg) | Ds]}.

warn(#l{file = F, diags = Ds} = L, Pos, Msg) ->
    L#l{diags = [bpc_diag:warning(F, Pos, Msg) | Ds]}.

map_acc(F, List, Acc0) ->
    {Rev, Acc} = lists:foldl(fun(X, {R, A}) -> {Y, A2} = F(X, A), {[Y | R], A2} end,
                             {[], Acc0}, List),
    {lists:reverse(Rev), Acc}.

int(I) -> integer_to_binary(I).

last(Full) -> lists:last(binary:split(Full, <<".">>, [global])).

parent_of(Full) ->
    case binary:matches(Full, <<".">>) of
        [] -> <<>>;
        Ms -> {P, _} = lists:last(Ms), binary:part(Full, 0, P)
    end.

join(<<>>, N) -> N;
join(S, N) -> <<S/binary, $., N/binary>>.
