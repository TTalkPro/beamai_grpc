-module(bpc_gen_json).
-moduledoc """
生成 JSON 映射与文本格式的入口（designs/protobuf-runtime.md §5、§6）。两者都是冷路径：生成模块只导出
`to_json/2,3`、`from_json/2,3`（转调 `bpb_json`）、`to_text/2,3`、`from_text/2,3`（转调 `bpb_text`）
和共用的字段元数据 `'$json'/1`，映射规则
（字段名、int64 字符串、浮点特殊值、base64、枚举、WKT 特殊格式、Any）都在运行时。

`'$json'(MsgName)` 返回：

```
#{oneof => tagged | flat,
  fields => [#{name := atom(), json := binary(), number := pos_integer(),
               label := single | repeated, presence := explicit | implicit,
               oneof := none | atom(), type := Type,
               text => binary()}],        % 只有 group 式字段有：文本格式里用的类型短名
  reserved => [binary()]}                 % 只在有保留字段名时出现（文本格式解析时跳过）
Type :: 标量原子 | {enum, Module, EnumName, Closed} | {message, Module, MsgName}
      | {map, KeyType, ValueType}
```

每个扩展也有一条（键是扩展全名，唯一的字段 `json` 为 `"[pkg.ext]"`），JSON 里的扩展靠它编解码。

编译选项 `{json, false}` 时都不生成。
""".

-export([functions/1]).

-import(bpc_gen_erl, [q/1, fmt/2, join/2]).

-doc "JSON 相关的全部函数文本。".
-spec functions(bpc_gen_erl:model()) -> iodata().
functions(#{json := false}) -> [];
functions(#{messages := Msgs, ext_msgs := XMsgs, module := Mod} = M) ->
    Real = [Msg || #{map_entry := false} = Msg <- Msgs] ++ XMsgs,
    Target = q(Mod),
    {ValueType, ToCall, FromCall} =
        case maps:get(msg_format, M, maps) of
            F when F =:= records; F =:= native_records ->
                {"term()",
                 ["bpb_json:to_json(", Target, ", '$to_map'(Msg, Name), Name, Opts)"],
                 ["'$from_map'(bpb_json:from_json(", Target,
                  ", Term, Name, Opts), Name)"]};
            _ ->
                {"map()",
                 ["bpb_json:to_json(", Target, ", Msg, Name, Opts)"],
                 ["bpb_json:from_json(", Target, ", Term, Name, Opts)"]}
        end,
    ["-spec to_json(", ValueType, ", atom()) -> json:encode_value().\n",
     ["to_json(Msg, Name) -> ", entry(ToCall), ".\n"],
     ["-spec to_json(", ValueType, ", atom(), list() | map()) -> json:encode_value().\n"],
     fmt("to_json(Msg, Name, Opts) -> ~ts.\n", [ToCall]),
     ["-spec from_json(term(), atom()) -> ", ValueType, ".\n"],
     ["from_json(Term, Name) -> ", entry(FromCall), ".\n"],
     ["-spec from_json(term(), atom(), list() | map()) -> ", ValueType, ".\n"],
     fmt("from_json(Term, Name, Opts) -> ~ts.\n", [FromCall]),
     ["-spec to_text(", ValueType, ", atom()) -> iodata().\n"],
     ["to_text(Msg, Name) -> ", entry(text_call(ToCall)), ".\n"],
     ["-spec to_text(", ValueType, ", atom(), list() | map()) -> iodata().\n"],
     fmt("to_text(Msg, Name, Opts) -> ~ts.\n", [text_call(ToCall)]),
     ["-spec from_text(iodata(), atom()) -> ", ValueType, ".\n"],
     ["from_text(Text, Name) -> ", entry(text_call(FromCall)), ".\n"],
     ["-spec from_text(iodata(), atom(), list() | map()) -> ", ValueType, ".\n"],
     fmt("from_text(Text, Name, Opts) -> ~ts.\n", [text_call(FromCall)]),
     "-doc false.\n-spec '$json'(atom()) -> map().\n",
     [fmt("'$json'(~ts) -> ~ts;\n", [q(N), meta(Msg, M)]) || #{name := N} = Msg <- Real],
     fmt("'$json'(Name) -> erlang:error({protobuf_json, unknown_message, #{message => Name, module => ~ts}}).\n",
         [q(Mod)])].

meta(#{fields := Fs} = Msg, M) ->
    Reserved = case maps:get(reserved, Msg, []) of
                   [] -> "";
                   Rs -> [", reserved => [", join(", ", [fmt("<<\"~ts\"/utf8>>", [R]) || R <- Rs]), "]"]
               end,
    fmt("#{oneof => ~ts, fields => [~ts]~ts}",
        [q(maps:get(oneof_mode, M)), join(", ", [field(F, M) || F <- Fs]), Reserved]).

%% group 式字段在文本格式里的名字（类型的短名）
text_name(#{group_like := true, msg := {_, TN}}) ->
    [", text => <<\"", lists:last(binary:split(atom_to_binary(TN), <<".">>, [global])), "\">>"];
text_name(_F) -> "".


field(#{name := N, json := J, number := Num, repeated := R, presence := P, oneof := O} = F, M) ->
    fmt("#{name => ~ts, json => ~ts, number => ~b, label => ~ts, presence => ~ts, oneof => ~ts, type => ~ts~ts}",
        [q(N), q(J), Num, q(case R of true -> repeated; false -> single end), q(P), q(O), type(F, M),
         text_name(F)]).

type(#{kind := map, key := K, value := V}, M) ->
    fmt("{map, ~ts, ~ts}", [type(K, M), type(V, M)]);
type(#{kind := enum, enum := E}, #{enum_refs := Refs, mods := Mods}) ->
    #{name := EN, file := EFile, closed := Closed} = maps:get(E, Refs),
    fmt("{enum, ~ts, ~ts, ~ts}", [q(maps:get(EFile, Mods)), q(EN), q(Closed)]);
type(#{kind := K, msg := {Where, N}}, #{module := Mod}) when K =:= message; K =:= group ->
    fmt("{message, ~ts, ~ts}", [q(case Where of local -> Mod; _ -> Where end), q(N)]);
type(#{kind := scalar, type := T}, _M) ->
    q(T).

%% 文本格式与 JSON 共用字段元数据，调用形状相同，只换运行时函数
text_call(Call) ->
    C1 = string:replace(Call, "bpb_json:to_json(", "bpb_text:to_text(", all),
    C2 = string:replace(C1, "bpb_json:from_json(", "bpb_text:from_text(", all),
    unicode:characters_to_binary(string:replace(C2, ", Term, ", ", Text, ", all)).

entry(Call) ->
    %% 两个参数的入口沿用三个参数的表达式，只把 Opts 换成 []
    unicode:characters_to_binary(string:replace(Call, ", Opts)", ", [])", all)).
