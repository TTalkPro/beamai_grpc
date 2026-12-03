# M7 gRPC 公共库

设计：[grpc-common.md](../designs/grpc-common.md)

- ☑ **M7-01** `bg_status`：码表、HTTP → gRPC 映射、RST_STREAM 映射。
- ☑ **M7-02** `bg_metadata`：键校验、保留键、`-bin` 的 base64（有无 padding、逗号拆分）、大小计算。
- ☑ **M7-03** `bg_timeout`：编解码、自动换单位、8 位上限、拒绝负数。
- ☑ **M7-04** `bg_message`：百分号编码 / 解码（非法序列时容错）。
- ☑ **M7-05** `bg_frame`：增量拆帧、长度上限提前检查、组帧。
- ☑ **M7-06** `bg_compress`：identity / gzip / deflate、流式解压并限制产出大小、注册表、accept-encoding 协商。
- ☑ **M7-07** `bg_codec` behaviour + proto / json 两个实现；`bg_headers` 的 content-type 解析。
- ☑ **M7-08** `bg_error`：`google.rpc.Status` ↔ `grpc-status-details-bin`（依赖 M4 生成 google/rpc 模块，可以后置）。
- ☑ **M7-09** `bg_telemetry`（telemetry 可选）。
- ☑ **M7-10** 测试：把规范里的例子全部转成用例；grpc-common.md §9 修正清单逐条对应测试。

验收：eunit + proper 全绿。

## 结果（2026-12-03）

- 模块：`beamai_grpc`（类型、`version/0`、`user_agent/0`）、`bg_status`、`bg_metadata`、`bg_timeout`、
  `bg_message`、`bg_frame`、`bg_compress` + behaviour `bg_compressor`、`bg_codec` + `bg_codec_proto` /
  `bg_codec_json`、`bg_headers`、`bg_error`、`bg_telemetry`。与设计稿的出入记在 grpc-common.md §10。
- M7-08 没有后置：`google_rpc_code_pb` / `google_rpc_status_pb` / `google_rpc_error_details_pb` 由
  `scripts/bootstrap.sh` 生成进 `apps/beamai_grpc/src`（`bpc_bootstrap:run_rpc/2`），`--check` 一并比较。
- 顺带修了 M4 生成器的一处缺口：只有枚举、没有消息的文件（google/rpc/code.proto）生成的消息函数
  总是报错，dialyzer 报 no_return / 不可能的 guard。这类文件现在带
  `-dialyzer({nowarn_function, [...]})`（`bpc_codegen_SUITE:enum_only`）。
- 测试（M7-10）：eunit 11 个模块 59 个用例，PropEr `prop_bg` 5 条性质（timeout 往返与误差、
  百分号编码往返与全函数性、metadata 往返与大小、任意切块的拆帧含 gzip）。`rebar3 check` 的
  别名加上了 `proper`。规范例子：PROTOCOL-HTTP2.md 的示例请求 / 响应、Percent-Encoded 字符集、
  timeout 单位、RST_STREAM 与 HTTP 状态映射表都逐条转成了用例。
- §9 修正清单与测试的对应：

  | 条目 | 用例 |
  |---|---|
  | 1 timeout 8 位 / 换单位 / 拒绝负数 / 无 deadline 不发头 | `bg_timeout_tests`、`prop_timeout_roundtrip`、`bg_headers_tests:request_headers_test` |
  | 2 grpc-message 双向百分号编码 | `bg_message_tests`、`prop_message_*`、`bg_headers_tests:trailers_test` |
  | 3 details 透传、`google.rpc.Status`、code 一致性校验 | `bg_error_tests:details_roundtrip_test`、`code_mismatch_test`、`malformed_test` |
  | 4 Trailers-Only、服务端响应不带 user-agent | `bg_headers_tests:trailers_only_test`、`response_headers_test`（真正走 Trailers-Only 的路径在 M8） |
  | 5 任意 `application/grpc+xxx`、非 gRPC 回 415 | `bg_headers_tests:content_type_test`、`not_grpc_test` |
  | 6 压缩按完整名匹配、不认识回 unimplemented + accept-encoding、不转原子 | `bg_compress_tests:negotiate_test`、`no_atoms_test`、`bg_headers_tests:unknown_encoding_test` |
  | 7 消息大小上限（读到头部即检查）、请求头大小上限 | `bg_frame_tests:max_recv_early_test`、`decompressed_limit_test`、`max_send_test`、`bg_compress_tests:bomb_test`、`bg_headers_tests:header_size_test` |
  | 8 RST_STREAM / HTTP 映射 | `bg_status_tests:rst_stream_test`、`http_test`、`bg_headers_tests:http_status_test`；取消信号与 cancel API 在 M8 / M9 |

- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 149/149，ct 59/59，proper 5/5；
  `scripts/bootstrap.sh --check`、`scripts/check-examples.sh` 通过。
