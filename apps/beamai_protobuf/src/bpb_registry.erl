-module(bpb_registry).
-moduledoc """
类型注册表（designs/protobuf-runtime.md §3）：消息 / 枚举 / 服务全限定名 → 生成模块，
文件名 → 模块，`{Extendee, Number}` / 扩展名 → 扩展定义。存在 `persistent_term` 里。

- 首次查找不到时扫描一次 `code:all_available()` 里以 `_pb` 结尾、导出 `message_names/0`
  的模块（代价高，只做一次）；
- `register/1` 显式登记（gRPC server 启动时对用到的模块调用，避免全量扫描）；
- 热升级或新加载模块后调 `refresh/0` 重建。
""".

-export([lookup/1, lookup_enum/1, lookup_service/1, lookup_file/1, lookup_ext/2,
         lookup_ext_name/1, register/1, refresh/0, modules/0]).

-define(KEY, {?MODULE, index}).

-type index() :: #{msgs := #{atom() => module()}, enums := #{atom() => module()},
                   services := #{binary() => module()}, files := #{binary() => module()},
                   exts := #{{atom(), pos_integer()} => map()}, ext_names := #{atom() => map()},
                   mods := [module()], scanned := boolean()}.

-doc "消息全名 → 模块。".
-spec lookup(atom()) -> {ok, module()} | error.
lookup(Name) -> find(msgs, Name).

-doc "枚举全名 → 模块。".
-spec lookup_enum(atom()) -> {ok, module()} | error.
lookup_enum(Name) -> find(enums, Name).

-doc "服务全名（二进制）→ 模块。".
-spec lookup_service(binary()) -> {ok, module()} | error.
lookup_service(Name) -> find(services, Name).

-doc ".proto 文件名 → 模块。".
-spec lookup_file(binary()) -> {ok, module()} | error.
lookup_file(Name) -> find(files, Name).

-doc "`{被扩展消息, 字段号}` → 扩展定义（`extensions/0` 里的 map）。".
-spec lookup_ext(atom(), pos_integer()) -> {ok, map()} | error.
lookup_ext(Extendee, Num) -> find(exts, {Extendee, Num}).

-doc "扩展全名 → 扩展定义。".
-spec lookup_ext_name(atom()) -> {ok, map()} | error.
lookup_ext_name(Name) -> find(ext_names, Name).

-doc "已登记的模块。".
-spec modules() -> [module()].
modules() -> maps:get(mods, index()).

-doc "显式登记一个生成模块（幂等）。".
-spec register(module()) -> ok.
register(Mod) ->
    {module, Mod} = code:ensure_loaded(Mod),
    Index = index(),
    case lists:member(Mod, maps:get(mods, Index)) of
        true -> ok;
        false -> persistent_term:put(?KEY, add(Mod, Index))
    end.

-doc "重新扫描全部可用的生成模块。".
-spec refresh() -> ok.
refresh() ->
    persistent_term:put(?KEY, scan(empty())).

%%--------------------------------------------------------------------

find(Kind, Key) ->
    Index = index(),
    case maps:find(Key, maps:get(Kind, Index)) of
        {ok, V} -> {ok, V};
        error ->
            case maps:get(scanned, Index) of
                true -> error;
                false ->
                    New = scan(Index),
                    persistent_term:put(?KEY, New),
                    maps:find(Key, maps:get(Kind, New))
            end
    end.

-spec index() -> index().
index() -> persistent_term:get(?KEY, empty()).

empty() ->
    #{msgs => #{}, enums => #{}, services => #{}, files => #{}, exts => #{}, ext_names => #{},
      mods => [], scanned => false}.

scan(Index) ->
    Cands = [list_to_atom(N) || {N, _, _} <- code:all_available(),
                                lists:suffix("_pb", N)],
    Mods = [M || M <- Cands, is_generated(M)],
    (lists:foldl(fun add/2, Index, Mods -- maps:get(mods, Index)))#{scanned := true}.

is_generated(M) ->
    case code:ensure_loaded(M) of
        {module, M} ->
            erlang:function_exported(M, message_names, 0)
                andalso erlang:function_exported(M, '$decode', 5);
        _ -> false
    end.

add(Mod, #{msgs := Ms, enums := Es, services := Ss, files := Fs, exts := Xs,
           ext_names := XNs, mods := Mods} = Index) ->
    Exts = Mod:extensions(),
    Index#{msgs := maps:merge(Ms, maps:from_list([{N, Mod} || N <- Mod:message_names()])),
           enums := maps:merge(Es, maps:from_list([{N, Mod} || N <- Mod:enum_names()])),
           services := maps:merge(Ss, maps:from_list([{N, Mod} || #{name := N} <- Mod:services()])),
           files := Fs#{Mod:file_name() => Mod},
           exts := maps:merge(Xs, maps:from_list([{{E, N}, X} || #{extendee := E, number := N} = X <- Exts])),
           ext_names := maps:merge(XNs, maps:from_list([{N, X} || #{name := N} = X <- Exts])),
           mods := [Mod | Mods]}.
