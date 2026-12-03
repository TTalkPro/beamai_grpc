-module(rebar3_beamai_grpc).
-moduledoc """
rebar3 插件入口（designs/rebar3-plugin.md）。注册 `protobuf` 命名空间下的三个 provider：

- `rebar3 protobuf compile [--force]`：生成 .erl / .hrl / gRPC 桩（增量）；
- `rebar3 protobuf clean`：按清单删除生成物；
- `rebar3 protobuf descriptor [--output FILE]`：写 FileDescriptorSet。

下游一般这样挂钩子：

```erlang
{provider_hooks, [{pre, [{compile, {protobuf, compile}}]},
                  {post, [{clean, {protobuf, clean}}]}]}.
```
""".

-export([init/1]).

-spec init(State) -> {ok, State} when State :: term().
init(State0) ->
    lists:foldl(fun(Mod, {ok, S}) -> Mod:init(S) end, {ok, State0},
                [rbg_prv_compile, rbg_prv_clean, rbg_prv_descriptor]).
