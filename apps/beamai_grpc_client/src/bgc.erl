-module(bgc).
-moduledoc """
调用 API（designs/grpc-client.md §5）。生成的客户端桩（`<pkg>_<svc>_client`）是这些函数的薄
封装；方法元数据 `Def` 是桩里的字面量（`path`、`input`、`output`、`pb_module` 等）。

```erlang
{ok, Resp, #{headers := H, trailers := T}} = bgc:unary(my_channel, Def, Req, #{timeout => 1000}).

{ok, S} = bgc:stream(my_channel, Def, #{}),
ok = bgc:send(S, Msg),
ok = bgc:close_send(S),
{ok, Msgs, Trailers} = bgc:recv_all(S, 5000).
```

调用选项（都可选）：

| 键 | 说明 |
|---|---|
| `timeout` | 毫秒；与 `deadline` 取早的。**没有缺省超时** |
| `deadline` | 相对毫秒，或 `{abs, 单调毫秒}` |
| `metadata` | `[{Key, Value}]`；`-bin` 结尾的键值是二进制，自动 base64 |
| `wait_for_ready` | 缺省 `false`：连不上立刻 `unavailable`；`true` 时一直等到连上或 deadline |
| `compression` | 请求压缩算法（覆盖 channel 的设置）；`identity` 不压缩 |
| `codec` | 编解码模块（缺省 `bg_codec_proto`；`bg_codec_json` 走 `application/grpc+json`） |

流句柄只能在创建它的进程里用（gun 的消息只发给这个进程），在别的进程里调用报
`{not_owner, S}`。流 API 的细节（背压、结束语义）见 `bgc_call`。
""".

-export([unary/4, stream/3, send/2, send/3, close_send/1, recv/1, recv/2, recv_all/1, recv_all/2,
         cancel/1, headers/1, headers/2, trailers/1, add_hooks/2, ctx/1]).

-type stream() :: bgc_call:stream().
-export_type([stream/0]).

-spec unary(term(), map(), term(), map()) ->
    {ok, term(), #{headers := beamai_grpc:metadata(), trailers := beamai_grpc:metadata()}}
    | {error, beamai_grpc:grpc_error()}.
unary(Channel, Def, Req, Opts) -> bgc_call:unary(Channel, Def, Req, Opts).

-doc "开流（四种方法都可以用；unary 方法用流 API 也行）。".
-spec stream(term(), map(), map()) -> {ok, stream()} | {error, beamai_grpc:grpc_error()}.
stream(Channel, Def, Opts) -> bgc_call:open(Channel, Def, Opts).

-spec send(stream(), term()) -> ok | {error, beamai_grpc:grpc_error() | closed}.
send(S, Msg) -> bgc_call:send(S, Msg, #{}).

-doc "选项：`compress => false` 这条消息不压缩。流已结束时返回它的错误（或 `closed`）。".
-spec send(stream(), term(), #{compress => boolean()}) -> ok | {error, beamai_grpc:grpc_error() | closed}.
send(S, Msg, Opts) -> bgc_call:send(S, Msg, Opts).

-spec close_send(stream()) -> ok.
close_send(S) -> bgc_call:close_send(S).

-spec recv(stream()) ->
    {ok, term()} | {headers, beamai_grpc:metadata()} | eos | {error, beamai_grpc:grpc_error() | timeout | closed}.
recv(S) -> bgc_call:recv(S, infinity).

-doc "见 `bgc_call:recv/2`。".
-spec recv(stream(), timeout()) ->
    {ok, term()} | {headers, beamai_grpc:metadata()} | eos | {error, beamai_grpc:grpc_error() | timeout | closed}.
recv(S, Timeout) -> bgc_call:recv(S, Timeout).

-spec recv_all(stream()) -> {ok, [term()], beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error() | timeout | closed}.
recv_all(S) -> bgc_call:recv_all(S, infinity).

-spec recv_all(stream(), timeout()) ->
    {ok, [term()], beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error() | timeout | closed}.
recv_all(S, Timeout) -> bgc_call:recv_all(S, Timeout).

-doc "RST_STREAM CANCEL。".
-spec cancel(stream()) -> ok.
cancel(S) -> bgc_call:cancel(S).

-spec headers(stream()) -> {ok, beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error() | timeout | closed}.
headers(S) -> bgc_call:headers(S, infinity).

-spec headers(stream(), timeout()) -> {ok, beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error() | timeout | closed}.
headers(S, Timeout) -> bgc_call:headers(S, Timeout).

-spec trailers(stream()) -> {ok, beamai_grpc:metadata()} | {error, beamai_grpc:grpc_error() | not_finished | closed}.
trailers(S) -> bgc_call:trailers(S).

-doc "流拦截器用：挂 `on_send` / `on_recv` 钩子，返回新句柄。".
-spec add_hooks(stream(), #{on_send => fun((term()) -> term()), on_recv => fun((term()) -> term())}) -> stream().
add_hooks(S, Hooks) -> bgc_call:add_hooks(S, Hooks).

-spec ctx(stream()) -> map().
ctx(S) -> bgc_call:ctx(S).
