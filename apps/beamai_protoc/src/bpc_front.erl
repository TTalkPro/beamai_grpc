-module(bpc_front).
-moduledoc """
编译器前端 + 中端的总入口：从 .proto 文件名到解释完选项、解析完特性、校验过的 IR。

过程照 protoc 的 `DescriptorBuilder::BuildFile`，诊断的内容和先后顺序都与 protoc 相同：

1. 构建一个文件时才去加载它（找文件、解析），然后**先**逐个构建它的依赖（深度优先），
   正在构建的文件链用来检测成环；
2. 文件头：包名长度 / 层数，登记包；import 重复、依赖不存在或失败；
3. build（`bpc_build`）与 cross-link（`bpc_link`）——两者的错误都收集，cross-link 照做；
   随后补字段号建议；
4. 闸门 1：前面没有错误才解释选项（`bpc_options`）、解析特性（`bpc_features`）；
5. 闸门 2：仍没有错误才做语义校验（`bpc_validate:options/3`）；已经有错误时反而要做
   map entry 冲突检测；
6. 之后每一步都要求到此为止没有错误：未使用的 import（警告）、登记延后的生命周期检查、
   命名风格、规模上限、可见性规则；
7. 某个根文件连同它的依赖都构建完之后，再统一做延后的特性 / 选项生命周期检查
   （警告只对命令行直接给出的文件报）。

一个文件有错误就算失败：符号表回滚到构建它之前，依赖它的文件在 import 处报
`Import "x" was not found or had errors.`，但仍会继续构建（与 protoc 相同）。
""".

-export([compile/2]).

-export_type([result/0]).

-define(DESCRIPTOR, <<"google/protobuf/descriptor.proto">>).
-define(MAX_PACKAGE, 511).
-define(MAX_PACKAGE_DEPTH, 100).                % protoc 36.2 的实际值（源码主干是 64）

-type result() :: #{order := [binary()],
                    files := bpc_imports:files(),
                    irs := #{binary() => map()},
                    resolved := #{binary() => bpc_features:resolved()},
                    locs := #{binary() => bpc_locs:locs()}}.

-doc """
编译 `Roots`（import 名，相对于某个 include 路径）。

选项：`include_paths`、`experimental_editions`。
返回 `{ok, Result, Warnings}` 或 `{error, Diags}`（Diags 含错误和警告，按产生顺序）。
""".
-spec compile([binary()], map()) -> {ok, result(), [bpc_diag:diag()]} | {error, [bpc_diag:diag()]}.
compile(Roots, Opts) ->
    St0 = #{opts => Opts, dirs => bpc_imports:dirs(Opts), roots => Roots,
            files => #{}, parsed => #{}, pending => [], order => [],
            table => #{}, index => bpc_options:empty_index(), irs => #{}, resolved => #{},
            locs => #{}, ranges => #{}, failed => #{}, diags => [], deferred => []},
    St = lists:foldl(fun(R, S) -> root(R, S) end, St0, [?DESCRIPTOR | Roots]),
    Diags = lists:reverse(maps:get(diags, St)),
    case bpc_diag:errors(Diags) =:= [] andalso
         lists:all(fun(R) -> is_map_key(R, maps:get(irs, St)) end, Roots) of
        true ->
            #{order := Order, files := Files, irs := Irs, resolved := Res, locs := Locs} = St,
            {ok, #{order => lists:reverse(Order), files => Files, irs => Irs, resolved => Res,
                   locs => Locs}, Diags};
        false ->
            {error, Diags}
    end.

%% 一个根文件是一个事务：构建完（含依赖）后做延后的生命周期检查
root(Name, St0) ->
    St1 = case maps:is_key(Name, maps:get(irs, St0)) orelse maps:is_key(Name, maps:get(failed, St0)) of
              true -> St0;
              false ->
                  case bpc_imports:find(Name, maps:get(dirs, St0)) of
                      false -> add_diags([bpc_diag:error(Name, none, "File not found.")],
                                         failed(Name, St0));
                      _ -> element(2, build(Name, St0))
                  end
          end,
    Deferred = lists:reverse(maps:get(deferred, St1)),
    add_diags(lists:append([lifetimes(D, St1) || D <- Deferred]), St1#{deferred := []}).

lifetimes({Name, Ir, Locs, Ctx}, #{roots := Roots}) ->
    Ds = bpc_features:lifetimes(Ir, Locs, Ctx),
    %% 警告只对命令行直接给出的文件报（protoc direct_input_files_）
    case lists:member(Name, Roots) of
        true -> Ds;
        false -> bpc_diag:errors(Ds)
    end.

%%====================================================================
%% 构建一个文件（protoc BuildFile）
%%====================================================================

%% 返回 {ok | error, St}
build(Name, St) ->
    #{irs := Irs, failed := Failed, pending := Pending} = St,
    if
        is_map_key(Name, Irs) -> {ok, St};
        is_map_key(Name, Failed) -> {error, St};
        true ->
            case lists:member(Name, Pending) of
                true -> {error, recursive_import(Name, St)};
                false -> load(Name, St)
            end
    end.

load(Name, St) ->
    case maps:find(Name, maps:get(parsed, St)) of
        {ok, Entry} -> start(Name, Entry, St);
        error ->
            case bpc_imports:find(Name, maps:get(dirs, St)) of
                false ->
                    {error, add_diags([bpc_diag:error(Name, none, "File not found.")],
                                      failed(Name, St))};
                Path ->
                    case bpc_imports:parse(Name, Path, maps:get(opts, St)) of
                        {ok, Entry, Warns} ->
                            St1 = add_diags(Warns, St),
                            start(Name, Entry, St1#{parsed := (maps:get(parsed, St1))#{Name => Entry}});
                        {error, Ds} ->
                            {error, add_diags(Ds, failed(Name, St))}
                    end
            end
    end.

%% protoc AddRecursiveImportError：报在闭环的那个文件上，位置是它 import 环上下一个文件处
recursive_import(Name, St) ->
    #{pending := Pending, parsed := Parsed} = St,
    Chain = lists:dropwhile(fun(N) -> N =/= Name end, lists:reverse(Pending)),
    Msg = ["File recursively imports itself: ", lists:join(" -> ", Chain ++ [Name])],
    Target = case Chain of
                 [_, Next | _] -> Next;
                 _ -> Name
             end,
    #{ast := Ast} = maps:get(Name, Parsed),
    add_diags([bpc_diag:error(Name, import_pos(Target, Ast), Msg)], St).

start(Name, #{ast := Ast} = Entry, St0) ->
    Pkg = case maps:get(package, Ast) of undefined -> <<>>; #{name := P} -> P end,
    Locs = bpc_locs:collect(Ast),
    case byte_size(Pkg) > ?MAX_PACKAGE of
        true ->
            {error, add_diags([bpc_diag:error(Name, bpc_locs:get(file, name, Locs),
                                              "Package name is too long")], failed(Name, St0))};
        false ->
            %% 先构建全部依赖（protoc 在 BuildFile 里急切地从后备数据库加载）
            St1 = St0#{pending := [Name | maps:get(pending, St0)]},
            Imports = maps:get(imports, Ast),
            DepOrder = [I || #{modifier := M} = I <- Imports, M =/= option]
                ++ [I || #{modifier := option} = I <- Imports],
            {DepOk, St2} = lists:foldl(fun(#{path := P}, {Acc, S}) ->
                                               {R, S2} = build(P, S),
                                               {Acc#{P => R =:= ok}, S2}
                                       end, {#{}, St1}, DepOrder),
            St3 = St2#{pending := tl(maps:get(pending, St2)),
                       files := (maps:get(files, St2))#{Name => Entry}},
            build_file(Name, Entry, Pkg, Locs, DepOrder, DepOk, St3)
    end.

build_file(Name, #{ast := Ast} = Entry, Pkg, Locs, DepOrder, DepOk, St0) ->
    #{table := Table0, files := Files} = St0,
    F = #{name => Name, locs => Locs, diags => []},
    Depth = length(binary:matches(Pkg, <<".">>)),
    case Depth > ?MAX_PACKAGE_DEPTH of
        true ->
            finish(err(F, bpc_locs:get(file, name, Locs), "Exceeds Maximum Package Depth"),
                   undefined, St0);
        false ->
            {Table1, PkgDs} = bpc_symbols:add_package(Name, Pkg, bpc_locs:get(file, name, Locs),
                                                      {Table0, []}),
            F1 = add(F, lists:reverse(PkgDs)),
            %% import：重复、依赖缺失 / 失败（import option 的缺失延后到有选项要解释时再报）
            ImportStep =
                fun(#{path := P, modifier := M}, {Fa, Seen}) ->
                        Fb = case lists:member(P, Seen) of
                                 true -> err(Fa, import_pos(P, Ast),
                                             ["Import \"", P, "\" was listed twice."]);
                                 false -> Fa
                             end,
                        %% import 自己：protoc 在这里直接放弃这个文件（环的错误已经报过）
                        case P of
                            Name -> throw({self_import, Fb});
                            _ -> ok
                        end,
                        Fc = case maps:get(P, DepOk) orelse M =:= option of
                                 true -> Fb;
                                 false -> import_error(P, Ast, Fb)
                             end,
                        {Fc, [P | Seen]}
                end,
            {F2, _} = try lists:foldl(ImportStep, {F1, []}, DepOrder)
                      catch throw:{self_import, Fs} -> {Fs, self_import}
                      end,
            MissingOptDeps = [P || #{path := P, modifier := option} <- DepOrder,
                                   not maps:get(P, DepOk)],
            {Ir0, IrDs} = bpc_ir:build(Entry),
            SelfImport = lists:any(fun(#{path := P}) -> P =:= Name end, DepOrder),
            case bpc_diag:errors(IrDs) of
                _ when SelfImport -> finish(F2, undefined, St0);
                [_ | _] -> finish(add(F2, IrDs), undefined, St0);
                [] ->
                    Scope = bpc_symbols:file_scope(Name, Files),
                    {Table2, BuildDs, Info} = bpc_build:run(Name, Ir0, Locs, Table1),
                    {Ir1, LinkDs, Used0} =
                        bpc_link:run(Ir0, #{file => Name, locs => Locs, table => Table2,
                                            scope => Scope, truncated => maps:get(truncated, Info),
                                            ranges => maps:get(ranges, St0),
                                            pool_exts => maps:get(ext_by_num, maps:get(index, St0)),
                                            resolved => maps:get(resolved, St0)}),
                    F3 = add(add(add(F2, BuildDs), LinkDs),
                             bpc_build:suggest(Name, Ir0, maps:get(hints, Info))),
                    F4 = case MissingOptDeps =/= [] andalso has_options(Ir1) of
                             true -> lists:foldl(fun(P, Fa) -> import_error(P, Ast, Fa) end,
                                                 F3, MissingOptDeps);
                             false -> F3
                         end,
                    later(Name, Ast, Ir1, Locs, Scope, Table2, Used0, DepOk, F4, St0)
            end
    end.

%% 闸门之后的各步（protoc BuildFileImpl 的后半段）
later(Name, Ast, Ir1, Locs, Scope, Table, Used0, DepOk, F0, St0) ->
    #{index := Index0, irs := Irs0, roots := Roots} = St0,
    %% 闸门 1：选项、特性
    {F1, Done} =
        case ok(F0) of
            false -> {F0, undefined};
            true ->
                Index = bpc_options:index_file(Ir1, Index0),
                {IrO, OptDs, Used1} = bpc_options:interpret(Ir1, Index, Table, Scope),
                CtxO = bpc_features:new(Index, Irs0#{Name => IrO}),
                {ResO, FeatDs} = bpc_features:resolve(IrO, Locs, CtxO),
                {add(add(F0, OptDs), FeatDs),
                 #{ir => IrO, res => ResO, index => Index, table => Table, ctx => CtxO,
                   scope => Scope, used => Used0 ++ Used1}}
        end,
    %% 闸门 2：语义校验
    F2 = gated(F1, fun(Fa) ->
                           #{ir := Ir, res := Res} = Done,
                           add(Fa, bpc_validate:options(Ir, Res, vctx(Name, Locs, Done, St0)))
                   end),
    %% protoc DetectMapConflicts：只在已经出错时做
    F3 = case ok(F2) of
             true -> F2;
             false -> add(F2, bpc_validate:map_conflicts(Ir1, Locs, Name))
         end,
    Steps =
        [fun(Fa) ->
                 add(Fa, unused_imports(Name, Ast, maps:get(used, Done), DepOk, Roots, St0))
         end,
         fun(Fa) -> Fa#{deferred => {Name, maps:get(ir, Done), Locs, maps:get(ctx, Done)}} end,
         fun(Fa) -> later_check(naming, Fa, Name, Locs, Done, St0) end,
         fun(Fa) -> later_check(limits, Fa, Name, Locs, Done, St0) end,
         fun(Fa) -> later_check(visibility, Fa, Name, Locs, Done, St0) end],
    F4 = lists:foldl(fun(Step, Fa) -> gated(Fa, Step) end, F3, Steps),
    finish(F4, Done, St0).

later_check(Check, F, Name, Locs, #{ir := Ir, res := Res} = Done, St) ->
    add(F, bpc_validate:Check(Ir, Res, vctx(Name, Locs, Done, St))).

gated(F, Step) ->
    case ok(F) of
        true -> Step(F);
        false -> F
    end.

vctx(Name, Locs, #{ctx := Ctx, table := Table, scope := Scope}, St) ->
    #{file => Name, locs => Locs, features => Ctx, irs => maps:get(irs, St),
      resolved => maps:get(resolved, St), files => maps:get(files, St),
      table => Table, scope => Scope}.

finish(#{name := Name, diags := RevDs} = F, Done, St0) ->
    St1 = add_diags(lists:reverse(RevDs), St0),
    case {ok(F), Done} of
        {true, #{ir := Ir, res := Res, index := Index, table := Table}} ->
            #{locs := Locs} = F,
            St2 = St1#{table := Table, index := Index,
                       irs := (maps:get(irs, St1))#{Name => Ir},
                       resolved := (maps:get(resolved, St1))#{Name => Res},
                       locs := (maps:get(locs, St1))#{Name => Locs},
                       ranges := maps:merge(maps:get(ranges, St1), bpc_link:ext_ranges(Ir)),
                       order := [Name | maps:get(order, St1)]},
            St3 = case F of
                      #{deferred := D} -> St2#{deferred := [D | maps:get(deferred, St2)]};
                      _ -> St2
                  end,
            {ok, St3};
        _ ->
            %% 失败：符号表不变（protoc 会回滚到构建这个文件之前）
            {error, failed(Name, St1)}
    end.

%% protoc LogUnusedDependency：只对命令行直接给出的文件；构建成功的依赖里，自身带
%% public import 的不算（它可能只是转发），用 import public 引入的也不算；import option 算。
unused_imports(Name, Ast, Used, DepOk, Roots, St) ->
    case lists:member(Name, Roots) of
        false -> [];
        true ->
            #{files := Files} = St,
            [bpc_diag:warning(Name, import_pos(P, Ast), ["Import ", P, " is unused."])
             || #{path := P, modifier := M} <- unique_imports(maps:get(imports, Ast)),
                M =/= public,
                maps:get(P, DepOk, false),
                not lists:member(P, Used),
                not has_public_imports(P, Files)]
    end.

unique_imports(Imports) ->
    {R, _} = lists:foldl(fun(#{path := P} = I, {Acc, Seen}) ->
                                 case lists:member(P, Seen) of
                                     true -> {Acc, Seen};
                                     false -> {[I | Acc], [P | Seen]}
                                 end
                         end, {[], []}, Imports),
    lists:reverse(R).

has_public_imports(P, Files) ->
    #{ast := #{imports := Imps}} = maps:get(P, Files),
    lists:any(fun(#{modifier := M}) -> M =:= public end, Imps).

%% 文件里有没有要解释的选项
has_options({pending, _, _, [_ | _]}) -> true;
has_options(M) when is_map(M) -> lists:any(fun has_options/1, maps:values(M));
has_options(L) when is_list(L) -> lists:any(fun has_options/1, L);
has_options(_) -> false.

import_error(P, Ast, F) ->
    err(F, import_pos(P, Ast), ["Import \"", P, "\" was not found or had errors."]).

%% 同名 import 写了两次时 protoc 取最后一次的位置
import_pos(P, Ast) ->
    case [Pos || #{path := Path, pos := Pos} <- maps:get(imports, Ast), Path =:= P] of
        [] -> none;
        Ps -> lists:last(Ps)
    end.

%%====================================================================

ok(#{diags := Ds}) -> bpc_diag:errors(Ds) =:= [].

err(#{name := Name, diags := Ds} = F, Pos, Msg) ->
    F#{diags := [bpc_diag:error(Name, Pos, Msg) | Ds]}.

add(#{diags := Ds} = F, New) -> F#{diags := lists:reverse(New, Ds)}.

failed(Name, St) ->
    St#{failed := (maps:get(failed, St))#{Name => true}}.

add_diags(Ds, St) ->
    St#{diags := lists:reverse(Ds, maps:get(diags, St))}.
