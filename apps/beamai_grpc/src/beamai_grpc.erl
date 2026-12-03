-module(beamai_grpc).
-moduledoc """
gRPC 公共库（designs/grpc-common.md）：server 与 client 共用的类型和纯函数，不碰网络。

| 模块 | 内容 |
|---|---|
| `bg_status` | 状态码、HTTP / RST_STREAM 映射 |
| `bg_error` | `grpc_error()`、`grpc-status-details-bin` ↔ `google.rpc.Status` |
| `bg_metadata` | metadata 规则与 `-bin` 编解码 |
| `bg_timeout` | `grpc-timeout` 与 deadline |
| `bg_message` | `grpc-message` 百分号编码 |
| `bg_frame` | Length-Prefixed-Message 拆帧 / 组帧 |
| `bg_compress` | 压缩注册表与协商 |
| `bg_codec` | 编解码器（proto / json） |
| `bg_headers` | 请求头、响应头、trailers、content-type |
| `bg_telemetry` | telemetry 事件 |
""".

-export([version/0, user_agent/0]).

-export_type([status/0, metadata/0, grpc_error/0, method_info/0,
              unary_interceptor/0, stream_interceptor/0, deadline/0]).

-type status() :: ok | cancelled | unknown | invalid_argument | deadline_exceeded
                | not_found | already_exists | permission_denied | resource_exhausted
                | failed_precondition | aborted | out_of_range | unimplemented
                | internal | unavailable | data_loss | unauthenticated.

-doc "有序、允许重复键；`-bin` 键的值是解码后的原始字节。".
-type metadata() :: [{binary(), binary()}].

-doc """
调用失败的结果。`details` 是 `google.protobuf.Any` 列表；`status_details` 是收到的原始
`grpc-status-details-bin`（透传用）；`trailers` 是自定义 metadata。
""".
-type grpc_error() :: #{status := status(),
                        message => unicode:unicode_binary(),
                        details => [map()],
                        status_details => binary(),
                        trailers => metadata()}.

-doc "单调时钟毫秒（`erlang:monotonic_time(millisecond)`），或不限。".
-type deadline() :: integer() | infinity.

-type method_info() :: #{service := binary(), method := binary(), path := binary(),
                         input_stream := boolean(), output_stream := boolean(),
                         atom() => term()}.

-type unary_interceptor() ::
    fun((Req :: term(), Ctx :: map(), Info :: method_info(),
         Next :: fun((term(), map()) -> term())) -> term()).

-type stream_interceptor() ::
    fun((Stream :: term(), Ctx :: map(), Info :: method_info(),
         Next :: fun((term(), map()) -> term())) -> term()).

-doc "库版本（app 的 vsn）。".
-spec version() -> string().
version() ->
    _ = application:load(beamai_grpc),
    case application:get_key(beamai_grpc, vsn) of
        {ok, V} -> V;
        undefined -> "0.0.0"
    end.

-doc "按 PROTOCOL-HTTP2.md 推荐的结构：`grpc-erlang-beamai/<版本> (OTP <版本>)`。".
-spec user_agent() -> binary().
user_agent() ->
    iolist_to_binary(["grpc-erlang-beamai/", version(), " (OTP ", erlang:system_info(otp_release), ")"]).
