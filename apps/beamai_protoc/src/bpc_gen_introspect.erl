-module(bpc_gen_introspect).
-moduledoc """
生成内省函数（designs/protoc.md §8.3）：`file_name/0`、`package/0`、`message_names/0`、
`enum_names/0`、`enum_symbol/2`、`enum_value/2`、`descriptor/0`、`dependencies/0`、
`services/0`、`service/1`、`extensions/0`。

`descriptor/0` 返回序列化的 FileDescriptorProto（运行时保留级，由调用方经
`descriptor` 选项传入）；自举的第一轮还没有 descriptor 编码器，生成为报错。
""".

-export([functions/1, erlang_name/1]).

-import(bpc_gen_erl, [q/1, fmt/2, join/2]).

-doc "内省相关的全部函数文本。".
-spec functions(bpc_gen_erl:model()) -> iodata().
functions(#{file := File, package := Pkg, messages := Msgs, enums := Enums} = M) ->
    MsgNames = [N || #{name := N, map_entry := false} <- Msgs],
    EnumNames = [N || #{name := N} <- Enums],
    ["-spec file_name() -> binary().\n", fmt("file_name() -> ~ts.\n", [q(File)]),
     "-spec package() -> binary().\n", fmt("package() -> ~ts.\n", [q(Pkg)]),
     "-spec message_names() -> [atom()].\n", fmt("message_names() -> ~ts.\n", [q(MsgNames)]),
     "-spec enum_names() -> [atom()].\n", fmt("enum_names() -> ~ts.\n", [q(EnumNames)]),
     enum_funs(Enums),
     descriptor(M),
     "-spec dependencies() -> [module()].\n", fmt("dependencies() -> ~ts.\n", [q(maps:get(deps, M))]),
     services(M),
     extensions(M)].

%% 没有枚举 / 服务时这些函数总是报错，spec 写 no_return()（dialyzer）
enum_funs([]) ->
    ["-spec enum_symbol(atom(), integer()) -> no_return().\n",
     "enum_symbol(Enum, _V) -> erlang:error({unknown_enum, Enum}).\n",
     "-spec enum_value(atom(), atom()) -> no_return().\n",
     "enum_value(Enum, _A) -> erlang:error({unknown_enum, Enum}).\n"];
enum_funs(Enums) ->
    ["-spec enum_symbol(atom(), integer()) -> atom() | integer().\n",
     [fmt("enum_symbol(~ts, V) -> de_~b(V);\n", [q(N), I]) || #{name := N, id := I} <- Enums],
     "enum_symbol(Enum, _V) -> erlang:error({unknown_enum, Enum}).\n",
     "-spec enum_value(atom(), atom()) -> integer().\n",
     [fmt("enum_value(~ts, A) when is_atom(A) -> ee_~b(A);\n", [q(N), I])
      || #{name := N, id := I} <- Enums],
     "enum_value(Enum, _A) -> erlang:error({unknown_enum, Enum}).\n"].

descriptor(#{descriptor := none}) ->
    ["-spec descriptor() -> no_return().\n",
     "descriptor() -> erlang:error(descriptor_not_generated).\n"];
descriptor(#{descriptor := Bin}) ->
    ["-spec descriptor() -> binary().\n", fmt("descriptor() -> ~ts.\n", [binary_literal(Bin)])].

%% 二进制字面量：用字节列表写，避免 ~p 把可打印字节转成字符串时的转义问题
binary_literal(Bin) ->
    ["<<", join(",", [integer_to_list(B) || <<B>> <= Bin]), ">>"].

services(#{services := Svcs}) ->
    Defs = [{N, service_def(S)} || #{name := N} = S <- Svcs],
    ["-spec services() -> [map()].\n",
     fmt("services() -> [~ts].\n", [join(", ", [D || {_, D} <- Defs])]),
     case Defs of
         [] -> "-spec service(binary()) -> no_return().\n";
         _ -> "-spec service(binary()) -> map().\n"
     end,
     [fmt("service(~ts) -> ~ts;\n", [q(N), D]) || {N, D} <- Defs],
     "service(Name) -> erlang:error({unknown_service, Name}).\n"].

service_def(#{name := SN, methods := Ms}) ->
    Methods = [fmt("#{name => ~ts, erlang_name => ~ts, path => ~ts, input => ~ts, output => ~ts, "
                   "input_stream => ~ts, output_stream => ~ts, idempotency => ~ts}",
                   [q(MN), q(erlang_name(MN)), q(<<"/", SN/binary, "/", MN/binary>>), q(I), q(O),
                    q(IS), q(OS), q(Idem)])
               || #{name := MN, input := I, output := O, input_stream := IS, output_stream := OS,
                    idempotency := Idem} <- Ms],
    fmt("#{name => ~ts, methods => [~ts]}", [q(SN), join(", ", Methods)]).

-doc "方法 / service 名转 Erlang 原子：`SayHello` → `say_hello`。".
-spec erlang_name(binary()) -> atom().
erlang_name(Name) ->
    S = unicode:characters_to_list(Name),
    list_to_atom(string:lowercase(snake(S, []))).

snake([], Acc) -> lists:reverse(Acc);
snake([C | R], []) -> snake(R, [C]);
snake([C | R], [P | _] = Acc) when C >= $A, C =< $Z, P =/= $_ ->
    Lower = (P >= $a andalso P =< $z) orelse (P >= $0 andalso P =< $9),
    NextLower = case R of [N | _] -> N >= $a andalso N =< $z; [] -> false end,
    case Lower orelse (P >= $A andalso P =< $Z andalso NextLower) of
        true -> snake(R, [C, $_ | Acc]);
        false -> snake(R, [C | Acc])
    end;
snake([C | R], Acc) -> snake(R, [C | Acc]).

extensions(#{extensions := Exts} = M) ->
    Defs = [fmt("#{extendee => ~ts, number => ~b, name => ~ts, module => ~ts, repeated => ~ts}",
                [q(Ext), N, q(Name), q(maps:get(module, M)), q(R)])
            || #{extendee := Ext, number := N, name := Name, repeated := R} <- Exts],
    ["-spec extensions() -> [map()].\n", fmt("extensions() -> [~ts].\n", [join(", ", Defs)])].
