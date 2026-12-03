# beamai_grpc：gRPC 公共库设计

状态：草案（2026-12-02）
上级：[00-overview.md](00-overview.md)
规范：.13 `~/.cache/beamai_grpc-refs/grpc/doc/` 下的 PROTOCOL-HTTP2.md、statuscodes.md、compression.md、http-grpc-status-mapping.md

这个 app 不碰网络，只放 server 和 client 共用的纯函数和类型。

## 1. 模块

| 模块 | 内容 |
|---|---|
| `beamai_grpc` | 公共类型（`status()`、`metadata()`、`grpc_error()`）、版本号、`user_agent/0` |
| `bg_status` | 17 个状态码：原子 ↔ 整数；HTTP 状态 → gRPC 状态合成；RST_STREAM 错误码 → 状态；"库不应生成的码"清单 |
| `bg_error` | 构造和解析 `grpc_error`；`grpc-status-details-bin` ↔ `google.rpc.Status`（含 error_details 各类型的帮助函数） |
| `bg_metadata` | metadata 规则：键校验、保留键过滤、`-bin` 的 base64（发不带 padding，收时有无都接受，按逗号拆分）、大小计算（name + value + 32） |
| `bg_timeout` | `grpc-timeout` 编解码：最多 8 位正整数 + `H/M/S/m/u/n`，超出时自动换更大的单位；deadline（单调时钟毫秒）↔ 剩余时间 |
| `bg_message` | `grpc-message` 百分号编码 / 解码；解码遇到非法序列时退回原文，不报错 |
| `bg_frame` | Length-Prefixed-Message：增量拆帧（接收缓冲 + 上限检查）、组帧（按需压缩） |
| `bg_compress` | 压缩注册表：内置 identity、gzip、deflate（`zlib`）；可注册自定义算法（behaviour `bg_compressor`）；`grpc-accept-encoding` 协商 |
| `bg_codec` | 编解码器 behaviour：`content_subtype/0`、`encode/2`、`decode/2`；内置 `bg_codec_proto`（缺省）、`bg_codec_json`（`application/grpc+json`） |
| `bg_headers` | 构造和校验请求头、响应头、trailers 的公共部分；content-type 解析（`application/grpc` 与 `application/grpc+<任意子类型>`） |
| `bg_telemetry` | telemetry 事件名与元数据约定（§7） |

## 2. 类型

```erlang
-type status() :: ok | cancelled | unknown | invalid_argument | deadline_exceeded
                | not_found | already_exists | permission_denied | resource_exhausted
                | failed_precondition | aborted | out_of_range | unimplemented
                | internal | unavailable | data_loss | unauthenticated.

-type metadata() :: [{binary(), binary()}].   % 有序、允许重复键；-bin 的值是解码后的原始字节

-type grpc_error() :: #{status := status(),
                        message => unicode:unicode_binary(),
                        details => [Any :: map()],          % google.protobuf.Any 列表
                        trailers => metadata()}.
```

- metadata 用有序列表而不是 map，因为规范允许重复键，并且要求保持顺序。另外提供 `bg_metadata:get/2`、`get_all/2` 等帮助函数。
- `-bin` 值在 API 层始终是原始字节，base64 只在 wire 层处理。

## 3. 状态映射

**HTTP 状态 → gRPC 状态**（客户端收不到 `grpc-status` 时使用）：

| HTTP | gRPC |
|---|---|
| 400 | internal |
| 401 | unauthenticated |
| 403 | permission_denied |
| 404 | unimplemented |
| 429、502、503、504 | unavailable |
| 其它（含 200 但没有 grpc-status） | unknown |
| 1xx | 跳过，继续等最终响应 |

**RST_STREAM / gun 流错误 → gRPC 状态**：

| HTTP/2 错误码 | gRPC 状态 |
|---|---|
| NO_ERROR、PROTOCOL_ERROR、INTERNAL_ERROR、FLOW_CONTROL_ERROR、SETTINGS_TIMEOUT、FRAME_SIZE_ERROR、COMPRESSION_ERROR、CONNECT_ERROR | internal |
| REFUSED_STREAM | unavailable（可以透明重试） |
| CANCEL | cancelled |
| ENHANCE_YOUR_CALM | resource_exhausted（message 写 "too_many_pings" 之类） |
| INADEQUATE_SECURITY | permission_denied |

连接断开时：客户端进行中的调用以 `unavailable` 结束，服务端进行中的调用以 `cancelled` 结束。

## 4. 分帧与大小上限

- `bg_frame:new(#{max_recv => Bytes, decompress => Alg})` 返回接收状态；`bg_frame:push(Bin, St) -> {[Msg], St} | {error, resource_exhausted | {internal, Why}}`。
  - 读到 5 字节头部后，先检查声明的长度是否超过上限，**超过就立刻报错**，不等数据收完（grpcbox 没做这一点）。
  - 压缩标志为 1 但本流没有协商 `grpc-encoding`，按规范报 internal。
- 解压后再检查一次上限，防止压缩炸弹：zlib 用流式解压，每产出一块就累计长度，超过即中止。
- 缺省上限：接收 4 MiB、发送不限，与 grpc-go 一致；都可以按 channel、server、方法配置。超限时：服务端回 `resource_exhausted`；客户端在发送时直接失败，返回 `resource_exhausted`。

## 5. 压缩协商

- 双方都把自己支持的算法放进 `grpc-accept-encoding`（服务端在响应头里，客户端在请求头里）。
- 收到不认识的 `grpc-encoding` 时：服务端回 `unimplemented`，并在 trailers 里带上 `grpc-accept-encoding`；客户端判为 internal。
- 发送端只能选对方 accept 列表里有的算法（服务端看请求的 accept-encoding；客户端看最近一次从这个连接拿到的响应头），否则退回 identity。
- 支持逐条消息关闭压缩：handler 或调用方在单条 send 上传 `#{compress => false}`。
- 算法名只按已注册的二进制名比对，**不转原子**。

## 6. 拦截器类型

server 和 client 共用同一种函数式拦截器形状，两边各自实现链路：

```erlang
%% unary
-type unary_interceptor() ::
    fun((Req :: term(), Ctx :: map(), Info :: method_info(),
         Next :: fun((term(), map()) -> Result)) -> Result).
%% 流
-type stream_interceptor() ::
    fun((Stream :: term(), Ctx :: map(), Info :: method_info(),
         Next :: fun((term(), map()) -> Result)) -> Result).
-type method_info() :: #{service := binary(), method := binary(), path := binary(),
                         input_stream := boolean(), output_stream := boolean()}.
```

流拦截器如果要看到每条消息，可以给流句柄包一层，覆盖 send/recv。具体做法在 server、client 的设计里分别写。

## 7. telemetry 事件

依赖 `telemetry`（可选：没有加载时退化为空操作，用 `code:ensure_loaded` 判断）。

| 事件 | 时机 |
|---|---|
| `[beamai_grpc, server, rpc, start / stop / exception]` | 服务端每个 RPC |
| `[beamai_grpc, client, rpc, start / stop / exception]` | 客户端每个 RPC |
| `[beamai_grpc, client, connection, state_change]` | 连接状态变化 |
| `[beamai_grpc, server, message, received / sent]` | 可选；按 server 配置打开，消息量大时开销明显 |

元数据统一包含 `service`、`method`、`status`、`peer`，以及 stop 事件的 `duration`。

## 8. 测试

- 纯函数全部 eunit 覆盖，PropEr 测试 timeout 与 percent-encoding 的往返。
- 规范里的例子（PROTOCOL-HTTP2.md 中的请求和响应示例、百分号编码示例）逐字转成测试用例。

## 9. 相对 grpcbox 的修正清单

下面每条都要有对应测试：

1. grpc-timeout 最多 8 位、换单位、拒绝负数；没设 deadline 就不发这个头，**不偷偷加缺省超时**。
2. grpc-message 双向百分号编码。
3. 透传 `grpc-status-details-bin`；支持 `google.rpc.Status`，并校验其中的 code 与 `grpc-status` 一致。
4. 立即失败时使用 Trailers-Only；服务端响应不带 `user-agent`。
5. 接受任意 `application/grpc+xxx`；非 gRPC 的 content-type 回 HTTP 415。
6. 压缩协商按完整算法名匹配，不认识的算法回 unimplemented 并附 accept-encoding，不转原子。
7. 消息大小上限与 resource_exhausted；请求头大小上限。
8. RST_STREAM 与 HTTP 状态的映射；取消信号传给 handler；客户端有 cancel API。

## 10. 实现记录（M7，2026-12-03）

与上文的出入：

- `bg_frame:push/2` 返回 `{ok, [Msg], St} | {error, grpc_error()}`（错误直接带状态和消息，server / client
  不用再翻译）；另有 `finish/1`：END_STREAM 时缓冲里还有半条消息判 `internal`。
- `bg_codec` 的 callback 是 `encode(Msg, Ctx)` / `decode(Bin, Ctx)`，返回 `{ok, _} | {error, _}`；
  `Ctx` 带 `type`（消息全名）和可选的 `pb_module`（桩里的方法元数据带着，省一次注册表查找）。
  `bg_codec:encode/3`、`decode/3` 把失败和异常统一成 `internal`（与 grpc-go 一致）。
- `user-agent` 也是保留键：不进 metadata（服务端经 `parse_request` 的 `user_agent` 字段拿到），
  这样 handler 原样回显 metadata 时不会把 `user-agent` 带进响应（§9.4）。
- `grpc_error()` 多一个可选的 `status_details`：收到的原始 `grpc-status-details-bin`，代理场景原样转发。
- `bg_headers:parse_request/2` 的错误分两种：`{error, {http, 415}}`（content-type 不是 gRPC），
  `{error, grpc_error(), ExtraTrailers}`（头太大、timeout 非法、编码不支持——最后一种
  ExtraTrailers 带 `grpc-accept-encoding`）。
- timeout 编码从最细的单位选起，换粗单位时向上取整；超过 `99999999H` 封顶；`0` 编成 `0n`。
- `bg_error:from_exception/3`：除 `throw({grpc_error, E})` 外一律 `unknown`，消息里不带异常细节。
- `bg_telemetry` 的接口是 `start/2`、`stop/3`、`exception/6`、`event/3`（server / client 的调用生命周期
  是异步的，不用 `telemetry:span/3`）。
- `google_rpc_*_pb` 由 `scripts/bootstrap.sh` 生成并提交在 `beamai_grpc/src`。
