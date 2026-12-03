-module(bgs_registry).
-moduledoc """
服务注册表（grpc-server.md §2）：`:path`（二进制）→ 方法条目，启动时建好，放进 cowboy 的
协议选项随连接走（不用全局状态，`child_spec/2` 也就没有副作用）。

两种写法：
- `[ImplModule]`：模块 `-behaviour` 了生成的 `<pkg>_<svc>_bhvr`，从 bhvr 的 `service/0`、
  `pb_module/0` 取方法元数据；
- `#{ServiceName => #{module => Impl, pb => PbModule}}`：从 `PbModule:service(ServiceName)` 取。

实现模块没导出的方法：启动时打一条警告，调用时回 `unimplemented`。
""".

-export([build/1, lookup/2, bhvr_of/1]).

-export_type([entry/0, registry/0]).

-type entry() :: #{service := binary(), method := binary(), path := binary(),
                   module := module(), function := atom(), pb_module := module(),
                   input := atom(), output := atom(),
                   input_stream := boolean(), output_stream := boolean(),
                   kind := unary | server_stream | client_stream | bidi,
                   implemented := boolean()}.
-type registry() :: #{binary() => entry()}.

-spec build([module()] | #{binary() => map()}) -> registry().
build(Services) when is_list(Services) ->
    maps:from_list(lists:append([entries(Impl, bhvr_of(Impl)) || Impl <- Services]));
build(Services) when is_map(Services) ->
    maps:from_list(lists:append(
                     [begin
                          #{module := Impl, pb := Pb} = Spec,
                          entries(Impl, {Pb, Pb:service(Name)})
                      end || Name := Spec <- Services])).

-spec lookup(binary(), registry()) -> {ok, entry()} | error.
lookup(Path, Registry) -> maps:find(Path, Registry).

-doc "实现模块 → `{PbModule, ServiceInfo}`（从它实现的生成 bhvr 取）。".
-spec bhvr_of(module()) -> {module(), map()}.
bhvr_of(Impl) ->
    {module, Impl} = code:ensure_loaded(Impl),
    Bhvrs = [B || {behaviour, Bs} <- Impl:module_info(attributes), B <- Bs]
        ++ [B || {behavior, Bs} <- Impl:module_info(attributes), B <- Bs],
    case [B || B <- Bhvrs, is_grpc_bhvr(B)] of
        [B | _] -> {B:pb_module(), B:service()};
        [] -> erlang:error({beamai_grpc_server, {no_grpc_behaviour, Impl}})
    end.

is_grpc_bhvr(B) ->
    code:ensure_loaded(B) =:= {module, B}
        andalso erlang:function_exported(B, service, 0)
        andalso erlang:function_exported(B, pb_module, 0).

entries(Impl, {Pb, #{name := Svc, methods := Ms}}) ->
    {module, Impl} = code:ensure_loaded(Impl),
    [begin
         Kind = kind(IS, OS),
         Arity = case Kind of unary -> 2; server_stream -> 2; _ -> 1 end,
         Impl1 = erlang:function_exported(Impl, F, Arity),
         Impl1 orelse logger:warning("beamai_grpc_server: ~ts does not export ~ts/~b for ~ts",
                                     [Impl, F, Arity, Path]),
         {Path, #{service => Svc, method => MN, path => Path, module => Impl, function => F,
                  pb_module => Pb, input => I, output => O, input_stream => IS, output_stream => OS,
                  kind => Kind, implemented => Impl1}}
     end || #{name := MN, erlang_name := F, path := Path, input := I, output := O,
              input_stream := IS, output_stream := OS} <- Ms].

kind(false, false) -> unary;
kind(false, true) -> server_stream;
kind(true, false) -> client_stream;
kind(true, true) -> bidi.
