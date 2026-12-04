-module(bgc_resolver).
-moduledoc """
名字解析（designs/grpc-client.md §3；naming.md）。

target 写法：

- `dns:///host:port`、`dns://authority/host:port`（authority 是 DNS 服务器的 IP[:端口]），或不带 scheme 的
  `host:port`（缺省 scheme 是 dns，端口缺省 443）；
- `ipv4:1.2.3.4:50051,1.2.3.5:50051`、`ipv6:[::1]:50051,[::2]:50051`；
- `unix:/path`、`unix:relative`、`unix:///abs/path`、`unix-abstract:name`；
- 直接给地址：`{Host, Port}` 或 `[{Host, Port}]`。

解析器实现本 behaviour；内置 `bgc_resolver_dns`（`dns`）和 `bgc_resolver_static`（其余写法）。
`register/2` 登记自定义 scheme（覆盖不了内置的）。

- `parse(Rest)`：scheme 后面的部分 → 解析器自己的 target；
- `resolve(Target, Opts)`：→ `{ok, [address()]}` 或 `{ok, [address()], Extra}`（可以阻塞，channel 在单独的
  进程里调）。Extra 目前只有 `service_config`：`{ok, bgc_service_config:t()}`（解析器给了合法的配置）、
  `none`（查了，没有配置，channel 改用 `service_config` 选项给的缺省配置）、`{error, Reason}`（配置不合法，
  channel 沿用当前配置）；不带这个键表示解析器不提供 service config（gRFC A2）；
- `dynamic()`：结果会不会变（`false` 时 channel 不做重新解析）。

地址：`{Host, Port}`（Host 是 IP 元组或主机名）或 `{unix, Path}`（抽象地址 Path 以 `<<0>>` 开头）。
""".

-export([parse_target/1, register/2, unregister/1, resolve/3]).

-type address() :: {inet:ip_address() | inet:hostname() | binary(), inet:port_number()} | {unix, binary()}.
-type extra() :: #{service_config => {ok, bgc_service_config:t()} | none | {error, term()}}.
-export_type([address/0, extra/0]).

-callback parse(string()) -> {ok, term()} | error.
-callback resolve(term(), map()) -> {ok, [address()]} | {ok, [address()], extra()} | {error, term()}.
-callback dynamic() -> boolean().

-define(KEY, {?MODULE, schemes}).

-doc "登记 scheme（小写字符串）→ 解析器模块。".
-spec register(string(), module()) -> ok | {error, builtin}.
register(Scheme, Mod) ->
    case lists:keymember(Scheme, 1, builtin()) of
        true -> {error, builtin};
        false -> persistent_term:put(?KEY, (custom())#{Scheme => Mod})
    end.

-spec unregister(string()) -> ok.
unregister(Scheme) ->
    persistent_term:put(?KEY, maps:remove(Scheme, custom())),
    ok.

-doc "target → `{ok, Module, ParsedTarget}`。".
-spec parse_target(term()) -> {ok, module(), term()} | error.
parse_target({_, P} = A) when is_integer(P) -> parse_target([A]);
parse_target([{_, _} | _] = L) ->
    case bgc_resolver_static:addresses(L) of
        {ok, As} -> {ok, bgc_resolver_static, As};
        error -> error
    end;
parse_target(B) when is_binary(B) -> parse_target(binary_to_list(B));
parse_target(S) when is_list(S), S =/= [] ->
    case string:split(S, ":") of
        [Scheme, Rest] ->
            case scheme(string:lowercase(Scheme)) of
                {ok, Mod} -> with(Mod, Mod:parse(Scheme ++ ":" ++ Rest));
                error -> with(bgc_resolver_dns, bgc_resolver_dns:parse(S))
            end;
        _ ->
            with(bgc_resolver_dns, bgc_resolver_dns:parse(S))
    end;
parse_target(_) -> error.

with(Mod, {ok, T}) -> {ok, Mod, T};
with(_, error) -> error.

-doc "解析一次（结果统一成三元组）。".
-spec resolve(module(), term(), map()) -> {ok, [address()], extra()} | {error, term()}.
resolve(Mod, Target, Opts) ->
    try Mod:resolve(Target, Opts) of
        {ok, As} -> {ok, As, #{}};
        {ok, As, Extra} when is_map(Extra) -> {ok, As, Extra};
        {error, _} = E -> E
    catch C:R -> {error, {C, R}}
    end.

builtin() ->
    [{"dns", bgc_resolver_dns}, {"ipv4", bgc_resolver_static}, {"ipv6", bgc_resolver_static},
     {"unix", bgc_resolver_static}, {"unix-abstract", bgc_resolver_static}].

custom() -> persistent_term:get(?KEY, #{}).

scheme(S) ->
    case lists:keyfind(S, 1, builtin()) of
        {_, M} -> {ok, M};
        false ->
            case custom() of
                #{S := M} -> {ok, M};
                _ -> error
            end
    end.
