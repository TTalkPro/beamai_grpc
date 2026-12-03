-module(bpb_descriptor).
-moduledoc """
读取各生成模块的 `descriptor/0`（序列化的 FileDescriptorProto），按文件名、符号名、
扩展号查找；`file_with_deps/1` 给出一个文件连同它全部依赖（依赖在前），
gRPC reflection 服务直接用这些函数。
""".

-export([by_file/1, by_symbol/1, by_extension/2, file_with_deps/1, extension_numbers/1]).

-doc "文件名 → 序列化的 FileDescriptorProto。".
-spec by_file(binary()) -> {ok, binary()} | error.
by_file(Name) ->
    case bpb_registry:lookup_file(Name) of
        {ok, Mod} -> {ok, Mod:descriptor()};
        error -> error
    end.

-doc "消息 / 枚举 / 服务 / 方法 / 扩展的全名 → 定义它的文件名。".
-spec by_symbol(binary()) -> {ok, binary()} | error.
by_symbol(Sym) ->
    Tries = [fun() -> bpb_registry:lookup_service(Sym) end,
             fun() -> bpb_registry:lookup_service(parent(Sym)) end,
             fun() -> atom_lookup(fun bpb_registry:lookup/1, Sym) end,
             fun() -> atom_lookup(fun bpb_registry:lookup_enum/1, Sym) end,
             fun() -> case atom_lookup(fun bpb_registry:lookup_ext_name/1, Sym) of
                          {ok, #{module := M}} -> {ok, M};
                          error -> error
                      end
             end],
    case first(Tries) of
        {ok, Mod} -> {ok, Mod:file_name()};
        error -> error
    end.

-doc "`{被扩展消息全名, 字段号}` → 定义扩展的文件名。".
-spec by_extension(binary(), pos_integer()) -> {ok, binary()} | error.
by_extension(Extendee, Num) ->
    case atom_lookup(fun(A) -> bpb_registry:lookup_ext(A, Num) end, Extendee) of
        {ok, #{module := Mod}} -> {ok, Mod:file_name()};
        error -> error
    end.

-doc "一个消息的全部已知扩展号。".
-spec extension_numbers(binary()) -> [pos_integer()].
extension_numbers(Extendee) ->
    _ = bpb_registry:lookup(binary_to_atom(Extendee)),
    lists:usort([N || M <- bpb_registry:modules(), #{extendee := E, number := N} <- M:extensions(),
                      atom_to_binary(E) =:= Extendee]).

-doc "文件连同全部依赖的 descriptor，依赖在前、不重复。".
-spec file_with_deps(binary()) -> {ok, [binary()]} | error.
file_with_deps(Name) ->
    case bpb_registry:lookup_file(Name) of
        {ok, Mod} -> {ok, [M:descriptor() || M <- lists:reverse(walk([Mod], []))]};
        error -> error
    end.

walk([], Acc) -> Acc;
walk([M | Rest], Acc) ->
    case lists:member(M, Acc) of
        true -> walk(Rest, Acc);
        false ->
            {module, M} = code:ensure_loaded(M),
            Acc1 = walk(M:dependencies(), Acc),
            walk(Rest, [M | Acc1])
    end.

atom_lookup(F, Bin) ->
    try binary_to_existing_atom(Bin) of
        A -> F(A)
    catch error:badarg -> error
    end.

first([]) -> error;
first([F | Rest]) ->
    case F() of
        {ok, _} = R -> R;
        error -> first(Rest)
    end.

parent(Sym) ->
    case binary:matches(Sym, <<".">>) of
        [] -> <<>>;
        Ms -> {P, _} = lists:last(Ms), binary:part(Sym, 0, P)
    end.
