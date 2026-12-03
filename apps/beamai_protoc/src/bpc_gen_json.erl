-module(bpc_gen_json).
-moduledoc """
生成 JSON 映射的入口（designs/protobuf-runtime.md §5）。JSON 是冷路径：生成模块只导出
`to_json/2,3`、`from_json/2,3`（转调 `bpb_json`）和字段元数据 `'$json'/1`，映射规则
（字段名、int64 字符串、浮点特殊值、base64、枚举、WKT 特殊格式、Any）都在运行时。

`'$json'(MsgName)` 返回：

```
#{oneof => tagged | flat,
  fields => [#{name := atom(), json := binary(), number := pos_integer(),
               label := single | repeated, presence := explicit | implicit,
               oneof := none | atom(), type := Type}]}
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
    ["-spec to_json(map(), atom()) -> json:encode_value().\n",
     fmt("to_json(Msg, Name) -> bpb_json:to_json(~ts, Msg, Name, []).\n", [q(Mod)]),
     "-spec to_json(map(), atom(), list() | map()) -> json:encode_value().\n",
     fmt("to_json(Msg, Name, Opts) -> bpb_json:to_json(~ts, Msg, Name, Opts).\n", [q(Mod)]),
     "-spec from_json(term(), atom()) -> map().\n",
     fmt("from_json(Term, Name) -> bpb_json:from_json(~ts, Term, Name, []).\n", [q(Mod)]),
     "-spec from_json(term(), atom(), list() | map()) -> map().\n",
     fmt("from_json(Term, Name, Opts) -> bpb_json:from_json(~ts, Term, Name, Opts).\n", [q(Mod)]),
     "-doc false.\n-spec '$json'(atom()) -> map().\n",
     [fmt("'$json'(~ts) -> ~ts;\n", [q(N), meta(Msg, M)]) || #{name := N} = Msg <- Real],
     fmt("'$json'(Name) -> erlang:error({protobuf_json, unknown_message, #{message => Name, module => ~ts}}).\n",
         [q(Mod)])].

meta(#{fields := Fs}, M) ->
    fmt("#{oneof => ~ts, fields => [~ts]}",
        [q(maps:get(oneof_mode, M)), join(", ", [field(F, M) || F <- Fs])]).

field(#{name := N, json := J, number := Num, repeated := R, presence := P, oneof := O} = F, M) ->
    fmt("#{name => ~ts, json => ~ts, number => ~b, label => ~ts, presence => ~ts, oneof => ~ts, type => ~ts}",
        [q(N), q(J), Num, q(case R of true -> repeated; false -> single end), q(P), q(O), type(F, M)]).

type(#{kind := map, key := K, value := V}, M) ->
    fmt("{map, ~ts, ~ts}", [type(K, M), type(V, M)]);
type(#{kind := enum, enum := E}, #{enum_refs := Refs, mods := Mods}) ->
    #{name := EN, file := EFile, closed := Closed} = maps:get(E, Refs),
    fmt("{enum, ~ts, ~ts, ~ts}", [q(maps:get(EFile, Mods)), q(EN), q(Closed)]);
type(#{kind := K, msg := {Where, N}}, #{module := Mod}) when K =:= message; K =:= group ->
    fmt("{message, ~ts, ~ts}", [q(case Where of local -> Mod; _ -> Where end), q(N)]);
type(#{kind := scalar, type := T}, _M) ->
    q(T).
