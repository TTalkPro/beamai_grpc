-module(bpc_symbols).
-moduledoc """
符号表与名字查找。

符号表的键是全限定名（不带前导点），覆盖 protoc 登记的全部符号：包（每一级前缀）、
消息（含合成的 map entry 与 group 消息）、枚举、枚举值（C++ 作用域：枚举值是枚举的
兄弟，不是子级）、服务、方法、字段、oneof、扩展。

查找规则照 protoc `DescriptorBuilder::LookupSymbolNoPlaceholder`：

- 以 `.` 开头是绝对名；
- 否则从 `relative_to` 逐级去掉最后一段，拼上名字的**第一段**去找；
  - 找到的是聚合（消息、枚举、服务、包）且名字还有后续部分：在它下面找剩余部分，
    找不到就报错，**不再往外层回退**；
  - 找到的不是聚合：继续往外层找；
  - 名字只有一段、按类型查找但找到的不是类型：继续往外层找；
  - 作用域去光了（顶层）：直接按整个名字查；
- 找到了但定义它的文件对当前文件不可见：记作 "not imported"（最后一次命中为准），
  与 "resolved to … innermost scope" 是两种状态，两条错误可能同时报；
- 包符号只有当前文件或某个依赖就在那个包里时才可见；命中依赖里的非包符号算用过这个 import；
- 只有当前文件、它的依赖（直接 import 加上依赖链上的 `import public`）里定义的符号才可见；
  `import option` 的文件只对选项（字段 / 扩展符号）可见。
""".

-export([add/7, add_package/4, lookup/4, lookup_t/4, map_entry_name/1, json_name/1,
         file_scope/2, scope_name/1]).

-export_type([table/0, symbol/0, scope/0]).

-type kind() :: package | message | enum | enum_value | service | method
              | field | oneof | extension.
-type symbol() :: #{kind := kind(), file := binary(), name := binary(),
                    pos := bpc_diag:pos() | none, parent := binary(),
                    visibility => atom(), nested => boolean()}.
-type table() :: #{binary() => symbol()}.
-type scope() :: #{file := binary(), visible := sets:set(binary()),
                   option_visible := sets:set(binary()),
                   packages := #{binary() => binary()}}.

%%====================================================================
%% 登记（由 bpc_build 按 protoc 的顺序调用）
%%====================================================================

-doc """
登记一个符号（protoc `AddSymbol`）。重名时在 `Pos` 报错，措辞与 protoc 相同。
`Extra` 并入符号（类型的 `visibility` / `nested`）。返回 `{Table, Diags, Added}`。
""".
-spec add(binary(), kind(), binary(), bpc_diag:pos() | none, map(), table(),
          [bpc_diag:diag()]) -> {table(), [bpc_diag:diag()], boolean()}.
add(File, Kind, Full, Pos, Extra, T, Ds) ->
    case maps:get(Full, T, undefined) of
        undefined ->
            Sym = maps:merge(#{kind => Kind, file => File, name => Full, pos => Pos,
                               parent => parent_of(Full)}, Extra),
            {T#{Full => Sym}, Ds, true};
        #{file := File} ->
            Msg = case parent_of(Full) of
                      <<>> -> ["\"", Full, "\" is already defined."];
                      P -> ["\"", last(Full), "\" is already defined in \"", P, "\"."]
                  end,
            {T, [err(File, Pos, Msg) | Ds], false};
        #{file := Other} ->
            {T, [err(File, Pos, ["\"", Full, "\" is already defined in file \"", Other, "\"."])
                 | Ds], false}
    end.

-doc "登记包的每一级前缀（protoc `AddPackage`）。".
-spec add_package(binary(), binary(), bpc_diag:pos() | none, {table(), [bpc_diag:diag()]}) ->
    {table(), [bpc_diag:diag()]}.
add_package(_File, <<>>, _Pos, Acc) ->
    Acc;
add_package(File, Pkg, Pos, Acc) ->
    Parts = binary:split(Pkg, <<".">>, [global]),
    {_, Acc2} = lists:foldl(
                  fun(Part, {Prefix, A}) ->
                          Name = join(Prefix, Part),
                          {Name, add_package1(File, Name, Pos, A)}
                  end, {<<>>, Acc}, Parts),
    Acc2.

add_package1(File, Name, Pos, {T, Ds} = Acc) ->
    case maps:get(Name, T, undefined) of
        undefined ->
            {T#{Name => #{kind => package, file => File, name => Name, pos => Pos,
                          parent => parent_of(Name)}}, Ds};
        #{kind := package} ->
            Acc;
        #{file := Other} ->
            {T, [err(File, Pos, ["\"", Name, "\" is already defined (as something other than a "
                                 "package) in file \"", Other, "\"."]) | Ds]}
    end.

%%====================================================================
%% 查找
%%====================================================================

-doc """
某个文件的可见范围：自身 + 直接依赖 + 依赖链上 `import public` 的传递闭包；
`import option` 的文件单独记录（只有字段 / 扩展对它可见）；另记各文件的包名。
""".
-spec file_scope(binary(), bpc_imports:files()) -> scope().
file_scope(File, Files) ->
    #{ast := #{imports := Imports}} = maps:get(File, Files),
    Direct = [P || #{path := P, modifier := M} <- Imports, M =/= option,
                   is_map_key(P, Files)],
    OptionDeps = [P || #{path := P, modifier := option} <- Imports, is_map_key(P, Files)],
    Visible = public_closure(Direct, Files, sets:from_list([File | Direct], [{version, 2}])),
    OptVisible = public_closure(OptionDeps, Files, sets:from_list(OptionDeps, [{version, 2}])),
    Pkgs = maps:from_list([{F, package_of(F, Files)}
                           || F <- sets:to_list(sets:union(Visible, OptVisible))]),
    #{file => File, visible => Visible, option_visible => OptVisible, packages => Pkgs}.

package_of(F, Files) ->
    case maps:get(F, Files) of
        #{ast := #{package := #{name := P}}} -> P;
        _ -> <<>>
    end.

public_closure([], _Files, Acc) ->
    Acc;
public_closure([F | Rest], Files, Acc) ->
    Pub = case maps:get(F, Files, undefined) of
              #{ast := #{imports := Imps}} -> [P || #{path := P, modifier := public} <- Imps,
                                                    is_map_key(P, Files)];
              undefined -> []
          end,
    New = [P || P <- Pub, not sets:is_element(P, Acc)],
    public_closure(New ++ Rest, Files, sets:union(Acc, sets:from_list(New, [{version, 2}]))).

-doc """
查找名字（protoc `LookupSymbolNoPlaceholder`）。`Mode`：`types`（单段名只认消息 /
枚举）或 `all`（`options` 与 `all` 相同）。`RelativeTo` 是发起查找的元素的全名。

返回 `{ok, FullName, Symbol}`，或 `{error, [Message]}`（protoc `AddNotDefinedError`
的一到两条消息）。
""".
-spec lookup(binary(), binary(), types | all | options, {table(), scope()}) ->
    {ok, binary(), symbol()} | {error, [iodata()]}.
lookup(Name, RelativeTo, Mode, Ctx) ->
    element(1, lookup_t(Name, RelativeTo, Mode, Ctx)).

-doc """
同 `lookup/4`，另外返回查找过程中命中过的、属于本文件或其依赖的非包符号所在的文件
（protoc 据此判断 import 是否用到：作用域逐层试探时的命中也算）。
""".
-spec lookup_t(binary(), binary(), types | all | options, {table(), scope()}) ->
    {{ok, binary(), symbol()} | {error, [iodata()]}, [binary()]}.
lookup_t(Name, RelativeTo, Mode, Ctx) ->
    St0 = #{undeclared => undefined, resolved => undefined, touched => []},
    {R, St} = lookup1(Name, RelativeTo, Mode, Ctx, St0),
    Touched = lists:usort(maps:get(touched, St)),
    case R of
        {ok, _, _} -> {R, Touched};
        null -> {{error, not_defined(Name, St, Ctx)}, Touched}
    end.

lookup1(<<$., Abs/binary>>, _RelativeTo, _Mode, Ctx, St) ->
    found(Abs, find(Abs, Ctx, St));
lookup1(Name, RelativeTo, Mode, Ctx, St) ->
    First = hd(binary:split(Name, <<".">>)),
    scopes(RelativeTo, Name, First, Mode, Ctx, St).

found(Full, {{ok, S}, St}) -> {{ok, Full, S}, St};
found(_Full, {null, St}) -> {null, St}.

scopes(Scope0, Name, First, Mode, Ctx, St0) ->
    case chop(Scope0) of
        none ->
            found(Name, find(Name, Ctx, St0));
        Scope ->
            Try = join(Scope, First),
            case find(Try, Ctx, St0) of
                {{ok, S}, St1} when byte_size(First) < byte_size(Name) ->
                    case aggregate(S) of
                        true ->
                            Full = <<Scope/binary, $., Name/binary>>,
                            case find(Full, Ctx, St1) of
                                {{ok, S2}, St2} -> {{ok, Full, S2}, St2};
                                {null, St2} -> {null, St2#{resolved := Full}}
                            end;
                        false ->
                            scopes(Scope, Name, First, Mode, Ctx, St1)
                    end;
                {{ok, S}, St1} ->
                    case Mode =/= types orelse is_type(S) of
                        true -> {{ok, Try, S}, St1};
                        false -> scopes(Scope, Name, First, Mode, Ctx, St1)
                    end;
                {null, St1} ->
                    scopes(Scope, Name, First, Mode, Ctx, St1)
            end
    end.

%% 去掉最后一段；没有点（已到顶层）时返回 none
chop(Scope) ->
    case binary:matches(Scope, <<".">>) of
        [] -> none;
        Ms -> {Pos, _} = lists:last(Ms), binary:part(Scope, 0, Pos)
    end.

%% protoc FindSymbol：找到后检查依赖关系；不可见时记下 possible_undeclared_dependency。
find(Full, {T, Scope}, St) ->
    #{file := Self, visible := Vis, option_visible := OVis} = Scope,
    case maps:get(Full, T, undefined) of
        undefined ->
            {null, St};
        #{kind := package} = S ->
            case in_package(Full, Scope) of
                true -> {{ok, S}, St};
                false -> {null, St#{undeclared := {maps:get(file, S), Full}}}
            end;
        #{file := F, kind := K} = S ->
            InDeps = sets:is_element(F, Vis) orelse sets:is_element(F, OVis),
            St1 = case InDeps of
                      true -> St#{touched := [F | maps:get(touched, St)]};
                      false -> St
                  end,
            case F =:= Self orelse sets:is_element(F, Vis)
                orelse (sets:is_element(F, OVis) andalso (K =:= field orelse K =:= extension)) of
                true -> {{ok, S}, St1};
                false -> {null, St1#{undeclared := {F, Full}}}
            end
    end.

%% 本文件或某个依赖属于这个包（或它的子包）
in_package(Pkg, #{packages := Pkgs}) ->
    lists:any(fun(P) -> P =:= Pkg orelse binary:longest_common_prefix([P, <<Pkg/binary, $.>>])
                            =:= byte_size(Pkg) + 1
              end, maps:values(Pkgs)).

aggregate(#{kind := K}) -> K =:= message orelse K =:= enum orelse K =:= service
                               orelse K =:= package.

is_type(#{kind := K}) -> K =:= message orelse K =:= enum.

not_defined(Name, #{undeclared := undefined, resolved := undefined}, _Ctx) ->
    [["\"", Name, "\" is not defined."]];
not_defined(Name, #{undeclared := U, resolved := R}, {_T, #{file := Cur}}) ->
    case U of
        undefined -> [];
        {F, UName} ->
            [["\"", UName, "\" seems to be defined in \"", F, "\", which is not imported by \"",
              Cur, "\".  To use it here, please add the necessary import."]]
    end ++
    case R of
        undefined -> [];
        _ -> [["\"", Name, "\" is resolved to \"", R, "\", which is not defined. The innermost "
               "scope is searched first in name resolution. Consider using a leading '.'(i.e., \".",
               Name, "\") to start from the outermost scope."]]
    end.

%%====================================================================
%% 命名工具（与 protoc 一致）
%%====================================================================

-doc "map 字段的 entry 消息名：`my_map` → `MyMapEntry`（protoc MapEntryName）。".
-spec map_entry_name(binary()) -> binary().
map_entry_name(Field) ->
    <<(camel(Field, true))/binary, "Entry">>.

-doc "字段的缺省 JSON 名：去掉下划线，下划线后的字母大写（protoc ToJsonName）。".
-spec json_name(binary()) -> binary().
json_name(Field) ->
    camel(Field, false).

camel(Bin, CapFirst) ->
    camel(Bin, CapFirst, <<>>).

camel(<<>>, _Cap, Acc) -> Acc;
camel(<<$_, R/binary>>, _Cap, Acc) -> camel(R, true, Acc);
camel(<<C, R/binary>>, true, Acc) when C >= $a, C =< $z -> camel(R, false, <<Acc/binary, (C - 32)>>);
camel(<<C, R/binary>>, _Cap, Acc) -> camel(R, false, <<Acc/binary, C>>).

%%====================================================================

join(<<>>, N) -> N;
join(S, N) -> <<S/binary, $., N/binary>>.

parent_of(Name) ->
    case chop(Name) of
        none -> <<>>;
        P -> P
    end.

last(Full) -> lists:last(binary:split(Full, <<".">>, [global])).

-doc "C++ 作用域说明里的作用域写法：`\"p\"` 或 `the global scope`。".
-spec scope_name(binary()) -> iodata().
scope_name(<<>>) -> <<"the global scope">>;
scope_name(S) -> [$", S, $"].

err(File, Pos, Msg) -> bpc_diag:error(File, Pos, Msg).
