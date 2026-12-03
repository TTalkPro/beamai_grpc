-module(bpc_build).
-moduledoc """
protoc 的 build 阶段（`DescriptorBuilder::BuildFileImpl` 里的 `BUILD_ARRAY` 那一段）：
按 descriptor 的数组顺序遍历 IR，登记符号，同时做 protoc 在这一阶段做的检查
（字段号、范围、保留号 / 保留名、枚举值的 C++ 作用域等）。

顺序与 protoc 完全相同，因为重名时报错的是后登记的那个、诊断也按产生顺序输出：

- 文件：message_type → enum_type → service → extension；
- 消息：oneof → field → enum → extension_range → extension → reserved_range →
  （嵌套深度检查）→ nested_type → **消息自身** → 消息级的范围 / 保留检查；
- 枚举：值（登记在枚举的外层作用域）→ reserved_range → **枚举自身** → 保留检查；
- 服务：方法 → **服务自身**。

字段号出错时 protoc 会给顶层消息附一条 "Suggested field numbers"，由 `suggest/3` 在
cross-link 之后补上。
""".

-export([run/4, suggest/3]).

-export_type([hints/0]).

-define(MAX_NUMBER, 536870911).
-define(FIRST_RESERVED, 19000).
-define(LAST_RESERVED, 19999).
-define(MAX_NAME, 65535).
-define(MAX_DEPTH, 32).

-type hint() :: #{count := non_neg_integer(), pos := bpc_diag:pos()}.
-type hints() :: #{binary() => hint()}.

-record(b, {file :: binary(),
            locs :: bpc_locs:locs(),
            table :: bpc_symbols:table(),
            diags = [] :: [bpc_diag:diag()],
            hints = #{} :: hints(),
            truncated = [] :: [binary()]}).

-doc """
对一个文件跑 build 阶段。返回 `{Table, Diags, Info}`；Info 里 `hints` 是要补字段号建议的
消息，`truncated` 是因嵌套过深而丢掉了嵌套类型的消息（cross-link 不再进去）。
""".
-spec run(binary(), map(), bpc_locs:locs(), bpc_symbols:table()) ->
    {bpc_symbols:table(), [bpc_diag:diag()], #{hints := hints(), truncated := [binary()]}}.
run(File, Ir, Locs, Table) ->
    Pkg = maps:get(package, Ir, <<>>),
    B0 = #b{file = File, locs = Locs, table = Table},
    B1 = lists:foldl(fun(M, B) -> message(M, Pkg, false, ?MAX_DEPTH, B) end, B0,
                     maps:get(message_type, Ir)),
    B2 = lists:foldl(fun(E, B) -> enum(E, Pkg, false, B) end, B1, maps:get(enum_type, Ir)),
    B3 = lists:foldl(fun(S, B) -> service(S, Pkg, B) end, B2, maps:get(service, Ir)),
    B4 = lists:foldl(fun(X, B) -> field(X, Pkg, undefined, true, B) end, B3,
                     maps:get(extension, Ir)),
    {B4#b.table, lists:reverse(B4#b.diags),
     #{hints => B4#b.hints, truncated => B4#b.truncated}}.

%%====================================================================
%% 消息
%%====================================================================

message(#{name := N} = M, Scope, Nested, Depth, B0) ->
    Full = join(Scope, N),
    B1 = lists:foldl(fun(#{name := O}, B) ->
                             OFull = join(Full, O),
                             add(oneof, OFull, none, #{}, B)
                     end, B0, maps:get(oneof_decl, M)),
    B2 = lists:foldl(fun(F, B) -> field(F, Full, Full, false, B) end, B1, maps:get(field, M)),
    B3 = lists:foldl(fun(E, B) -> enum(E, Full, true, B) end, B2, maps:get(enum_type, M)),
    B4 = foldl_i(fun(R, I, B) -> ext_range(R, I, Full, B) end, B3, maps:get(extension_range, M)),
    B5 = lists:foldl(fun(X, B) -> field(X, Full, Full, true, B) end, B4, maps:get(extension, M)),
    B6 = foldl_i(fun(R, I, B) -> reserved_range(R, I, Full, B) end, B5,
                 maps:get(reserved_range, M)),
    case Depth - 1 of
        D when D =< 0 ->
            %% protoc 在这里 return：嵌套类型丢掉，消息自身也不登记
            B7 = err(B6, loc(B6, Full, other), "Reached maximum recursion limit for nested messages."),
            B7#b{truncated = [Full | B7#b.truncated]};
        D ->
            B7 = lists:foldl(fun(Sub, B) -> message(Sub, Full, true, D, B) end, B6,
                             maps:get(nested_type, M)),
            message_checks(M, Full, Nested, B7)
    end.

message_checks(M, Full, Nested, B0) ->
    ResNames = maps:get(reserved_name, M),
    B1 = lists:foldl(fun(RN, B) when byte_size(RN) > ?MAX_NAME ->
                             err(B, loc(B, Full, name), "Reserved name too long.");
                        (_, B) -> B
                     end, B0, ResNames),
    B2 = add(message, Full, name_loc(B1, Full, message), type_extra(M, Nested), B1),
    Reserved = indexed(maps:get(reserved_range, M)),
    B3 = lists:foldl(
           fun({I, #{start := S1, 'end' := E1}}, B) ->
                   lists:foldl(
                     fun({_J, #{start := S2, 'end' := E2}}, Bb) when E1 > S2, E2 > S1 ->
                             err(Bb, range_loc(Bb, Full, reserved, I),
                                 ["Reserved range ", int(S2), " to ", int(E2 - 1),
                                  " overlaps with already-defined range ", int(S1), " to ",
                                  int(E1 - 1), "."]);
                        (_, Bb) -> Bb
                     end, B, [X || {J, _} = X <- Reserved, J > I])
           end, B2, Reserved),
    B4 = dup_reserved_names(ResNames, fun(N) -> ["Field name \"", N, "\" is reserved multiple times."] end,
                            loc(B3, Full, name), B3),
    ExtRanges = indexed(maps:get(extension_range, M)),
    B5 = lists:foldl(
           fun(#{name := FN, number := Num}, B) ->
                   FFull = join(Full, FN),
                   Ba = lists:foldl(
                          fun({J, #{start := S, 'end' := E}}, Bb) when S =< Num, Num < E ->
                                  P = range_loc(Bb, Full, extensions, J),
                                  err(hint(Full, P, 0, 1, Bb), P,
                                      ["Extension range ", int(S), " to ", int(E - 1),
                                       " includes field \"", FN, "\" (", int(Num), ")."]);
                             (_, Bb) -> Bb
                          end, B, ExtRanges),
                   Bc = lists:foldl(
                          fun({J, #{start := S, 'end' := E}}, Bb) when S =< Num, Num < E ->
                                  P = range_loc(Bb, Full, reserved, J),
                                  err(hint(Full, P, 0, 1, Bb), P,
                                      ["Field \"", FN, "\" uses reserved number ", int(Num), "."]);
                             (_, Bb) -> Bb
                          end, Ba, Reserved),
                   case lists:member(FN, ResNames) of
                       true -> err(Bc, loc(Bc, FFull, name), ["Field name \"", FN, "\" is reserved."]);
                       false -> Bc
                   end
           end, B4, maps:get(field, M)),
    lists:foldl(
      fun({I, #{start := S1, 'end' := E1}}, B) ->
              Ba = lists:foldl(
                     fun({_, #{start := S2, 'end' := E2}}, Bb) when E1 > S2, E2 > S1 ->
                             err(Bb, range_loc(Bb, Full, extensions, I),
                                 ["Extension range ", int(S1), " to ", int(E1 - 1),
                                  " overlaps with reserved range ", int(S2), " to ",
                                  int(E2 - 1), "."]);
                        (_, Bb) -> Bb
                     end, B, Reserved),
              lists:foldl(
                fun({J, #{start := S2, 'end' := E2}}, Bb) when J > I, E1 > S2, E2 > S1 ->
                        err(Bb, range_loc(Bb, Full, extensions, I),
                            ["Extension range ", int(S2), " to ", int(E2 - 1),
                             " overlaps with already-defined range ", int(S1), " to ",
                             int(E1 - 1), "."]);
                   (_, Bb) -> Bb
                end, Ba, ExtRanges)
      end, B5, ExtRanges).

ext_range(#{start := S, 'end' := E}, I, Msg, B0) ->
    P = range_loc(B0, Msg, extensions, I),
    B1 = case S =< 0 of
             true -> err(hint(Msg, P, S, E, B0), P, "Extension numbers must be positive integers.");
             false -> B0
         end,
    case S >= E of
        true -> err(B1, P, "Extension range end number must be greater than start number.");
        false -> B1
    end.

reserved_range(#{start := S, 'end' := E}, I, Msg, B0) ->
    P = range_loc(B0, Msg, reserved, I),
    B1 = case S =< 0 of
             true -> err(hint(Msg, P, S, E, B0), P, "Reserved numbers must be positive integers.");
             false -> B0
         end,
    case S >= E of
        true -> err(B1, P, "Reserved range end number must be greater than start number.");
        false -> B1
    end.

%%====================================================================
%% 字段 / 扩展（protoc BuildFieldOrExtension）
%%====================================================================

%% Parent：所在消息的全名（字段号建议记在它名下），文件级扩展是 undefined
field(#{name := N, number := Num, label := Label} = F, Scope, Parent, IsExt, B0) ->
    Full = join(Scope, N),
    B1 = case Label =:= 'LABEL_REQUIRED' andalso IsExt of
             true -> err(B0, loc(B0, Full, type), ["The extension ", Full, " cannot be required."]);
             false -> B0
         end,
    HasDefault = is_map_key(default_value, F) orelse is_map_key('$default', F),
    B2 = case HasDefault andalso Label =:= 'LABEL_REPEATED' of
             true -> err(B1, loc(B1, Full, default_value), "Repeated fields can't have default values.");
             false -> B1
         end,
    B3 = case HasDefault andalso maps:get(type, F, undefined) =:= 'TYPE_GROUP' of
             true -> err(B2, loc(B2, Full, default_value), "Messages can't have default values.");
             false -> B2
         end,
    P = loc(B3, Full, number),
    B4 = if
             Num =< 0 ->
                 err(hint(Parent, P, 0, 1, B3), P, "Field numbers must be positive integers.");
             not IsExt andalso Num > ?MAX_NUMBER ->
                 err(hint(Parent, P, 0, 1, B3), P,
                     ["Field numbers cannot be greater than ", int(?MAX_NUMBER), "."]);
             true -> B3
         end,
    Kind = case IsExt of true -> extension; false -> field end,
    add(Kind, Full, name_loc(B4, Full, field), #{}, B4).

%%====================================================================
%% 枚举
%%====================================================================

enum(#{name := N} = E, Scope, Nested, B0) ->
    Full = join(Scope, N),
    Values = maps:get(value, E),
    B1 = case Values of
             [] -> err(B0, loc(B0, Full, name), "Enums must contain at least one value.");
             _ -> B0
         end,
    {B2, _} = lists:foldl(
                fun(#{name := V}, {B, Inner}) ->
                        VFull = join(Scope, V),
                        VPos = name_loc(B, VFull, enum_value),
                        {Ba, Added} = add_r(enum_value, VFull, VPos, #{enum => Full}, B),
                        InnerAdded = not lists:member(V, Inner),
                        Bb = case InnerAdded andalso not Added of
                                 true ->
                                     err(Ba, VPos,
                                         ["Note that enum values use C++ scoping rules, meaning "
                                          "that enum values are siblings of their type, not "
                                          "children of it.  Therefore, \"", V, "\" must be unique "
                                          "within ", bpc_symbols:scope_name(Scope),
                                          ", not just within \"", N, "\"."]);
                                 false -> Ba
                             end,
                        {Bb, [V | Inner]}
                end, {B1, []}, Values),
    Reserved = indexed(maps:get(reserved_range, E)),
    B3 = lists:foldl(fun({I, #{start := S, 'end' := En}}, B) when S > En ->
                             err(B, range_loc(B, Full, reserved, I),
                                 "Reserved range end number must be greater than start number.");
                        (_, B) -> B
                     end, B2, Reserved),
    ResNames = maps:get(reserved_name, E),
    B4 = lists:foldl(fun(RN, B) when byte_size(RN) > ?MAX_NAME ->
                             err(B, loc(B, Full, name), "Reserved name too long.");
                        (_, B) -> B
                     end, B3, ResNames),
    B5 = add(enum, Full, name_loc(B4, Full, enum), type_extra(E, Nested), B4),
    B6 = lists:foldl(
           fun({I, #{start := S1, 'end' := E1}}, B) ->
                   lists:foldl(
                     fun({J, #{start := S2, 'end' := E2}}, Bb) when J > I, E1 >= S2, E2 >= S1 ->
                             err(Bb, range_loc(Bb, Full, reserved, I),
                                 ["Reserved range ", int(S2), " to ", int(E2),
                                  " overlaps with already-defined range ", int(S1), " to ",
                                  int(E1), "."]);
                        (_, Bb) -> Bb
                     end, B, Reserved)
           end, B5, Reserved),
    B7 = dup_reserved_names(ResNames,
                            fun(RN) -> ["Enum value \"", RN, "\" is reserved multiple times."] end,
                            loc(B6, Full, name), B6),
    lists:foldl(
      fun(#{name := V, number := Num}, B) ->
              Ba = lists:foldl(
                     fun({J, #{start := S, 'end' := En}}, Bb) when S =< Num, Num =< En ->
                             err(Bb, range_loc(Bb, Full, reserved, J),
                                 ["Enum value \"", V, "\" uses reserved number ", int(Num), "."]);
                        (_, Bb) -> Bb
                     end, B, Reserved),
              case lists:member(V, ResNames) of
                  true -> err(Ba, loc(Ba, join(Scope, V), name), ["Enum value \"", V, "\" is reserved."]);
                  false -> Ba
              end
      end, B7, Values).

%%====================================================================
%% 服务
%%====================================================================

service(#{name := N} = S, Pkg, B0) ->
    Full = join(Pkg, N),
    B1 = lists:foldl(fun(#{name := M}, B) ->
                             MFull = join(Full, M),
                             add(method, MFull, name_loc(B, MFull, method), #{}, B)
                     end, B0, maps:get(method, S)),
    add(service, Full, name_loc(B1, Full, service), #{}, B1).

%%====================================================================
%% 字段号建议（protoc SuggestFieldNumbers；只看顶层消息）
%%====================================================================

-doc "cross-link 之后为顶层消息补 \"Suggested field numbers\"。".
-spec suggest(binary(), map(), hints()) -> [bpc_diag:diag()].
suggest(File, Ir, Hints) ->
    Pkg = maps:get(package, Ir, <<>>),
    lists:append(
      [case maps:find(Full, Hints) of
           {ok, #{count := C, pos := P}} when C > 0 ->
               [bpc_diag:error(File, P, ["Suggested field numbers for ", Full, ": ",
                                         lists:join(", ", [int(X) || X <- free_numbers(M, min(3, C))])])];
           _ -> []
       end || #{name := N} = M <- maps:get(message_type, Ir), Full <- [join(Pkg, N)]]).

free_numbers(M, Count) ->
    Ordinals = lists:foldl(fun add_ordinal/2, [],
                           [Num || #{number := Num} <- maps:get(field, M) ++ maps:get(extension, M)]),
    Ranges = [R || #{start := S, 'end' := E} <- maps:get(reserved_range, M)
                       ++ maps:get(extension_range, M),
                   R <- clamp_range(S, E)],
    Used = lists:sort(lists:reverse(Ordinals) ++ Ranges
                      ++ [{?MAX_NUMBER, ?MAX_NUMBER + 1}, {?FIRST_RESERVED, ?LAST_RESERVED}]),
    pick(Used, 1, Count, []).

add_ordinal(O, Acc) when O =< 0; O > ?MAX_NUMBER -> Acc;
add_ordinal(O, [{From, O} | Rest]) -> [{From, O + 1} | Rest];
add_ordinal(O, Acc) -> [{O, O + 1} | Acc].

clamp_range(S, E) ->
    C = fun(X) -> max(0, min(?MAX_NUMBER + 1, X)) end,
    case C(S) < C(E) of
        true -> [{C(S), C(E)}];
        false -> []
    end.

pick(_, _Cur, 0, Acc) -> lists:reverse(Acc);
pick([], _Cur, _N, Acc) -> lists:reverse(Acc);
pick([{From, To} | Rest] = Rs, Cur, N, Acc) ->
    case Cur < From of
        true -> pick(Rs, Cur + 1, N - 1, [Cur | Acc]);
        false -> pick(Rest, max(Cur, To), N, Acc)
    end.

%%====================================================================
%% 工具
%%====================================================================

%% protoc MessageHints::RequestHintOnFieldNumbers
hint(undefined, _Pos, _S, _E, B) -> B;
hint(Msg, Pos, S, E, #b{hints = H} = B) ->
    Fit = fun(X) -> min(max(X, 0), ?MAX_NUMBER) end,
    case maps:get(Msg, H, undefined) of
        undefined -> B#b{hints = H#{Msg => #{count => Fit(Fit(Fit(E) - Fit(S))), pos => Pos}}};
        #{count := C} = Hint ->
            B#b{hints = H#{Msg => Hint#{count := Fit(C + Fit(Fit(E) - Fit(S)))}}}
    end.

type_extra(D, Nested) ->
    #{visibility => maps:get(visibility, D, 'VISIBILITY_UNSET'), nested => Nested}.

add(Kind, Full, Pos, Extra, B) ->
    element(1, add_r(Kind, Full, Pos, Extra, B)).

add_r(Kind, Full, Pos, Extra, #b{file = F, table = T, diags = Ds} = B) ->
    {T2, Ds2, Added} = bpc_symbols:add(F, Kind, Full, Pos, Extra, T, Ds),
    {B#b{table = T2, diags = Ds2}, Added}.

dup_reserved_names(Names, MsgFun, Pos, B0) ->
    {B, _} = lists:foldl(fun(N, {B1, Seen}) ->
                                 case lists:member(N, Seen) of
                                     true -> {err(B1, Pos, MsgFun(N)), Seen};
                                     false -> {B1, [N | Seen]}
                                 end
                         end, {B0, []}, Names),
    B.

loc(#b{locs = L}, Elem, Kind) -> bpc_locs:get(Elem, Kind, L).

%% 登记符号时的位置：按元素种类区分（重名时几个元素共用一个全名）
%% 按种类取：重名时（例如 map entry 与同名枚举）不能拿到别的元素的位置
name_loc(#b{locs = L}, Elem, Kind) -> bpc_locs:get(Elem, {name, Kind}, L).

range_loc(#b{locs = L}, Owner, Kind, I) -> bpc_locs:get({range, Owner, Kind, I}, number, L).

err(#b{file = F, diags = Ds} = B, Pos, Msg) ->
    B#b{diags = [bpc_diag:error(F, Pos, Msg) | Ds]}.

indexed(L) -> lists:zip(lists:seq(0, length(L) - 1), L).

foldl_i(F, Acc0, L) ->
    lists:foldl(fun({I, X}, Acc) -> F(X, I, Acc) end, Acc0, indexed(L)).

int(I) -> integer_to_binary(I).

join(<<>>, N) -> N;
join(S, N) -> <<S/binary, $., N/binary>>.
