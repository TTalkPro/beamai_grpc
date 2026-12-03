# M7 gRPC 公共库

设计：[grpc-common.md](../designs/grpc-common.md)

- ☐ **M7-01** `bg_status`：码表、HTTP → gRPC 映射、RST_STREAM 映射。
- ☐ **M7-02** `bg_metadata`：键校验、保留键、`-bin` 的 base64（有无 padding、逗号拆分）、大小计算。
- ☐ **M7-03** `bg_timeout`：编解码、自动换单位、8 位上限、拒绝负数。
- ☐ **M7-04** `bg_message`：百分号编码 / 解码（非法序列时容错）。
- ☐ **M7-05** `bg_frame`：增量拆帧、长度上限提前检查、组帧。
- ☐ **M7-06** `bg_compress`：identity / gzip / deflate、流式解压并限制产出大小、注册表、accept-encoding 协商。
- ☐ **M7-07** `bg_codec` behaviour + proto / json 两个实现；`bg_headers` 的 content-type 解析。
- ☐ **M7-08** `bg_error`：`google.rpc.Status` ↔ `grpc-status-details-bin`（依赖 M4 生成 google/rpc 模块，可以后置）。
- ☐ **M7-09** `bg_telemetry`（telemetry 可选）。
- ☐ **M7-10** 测试：把规范里的例子全部转成用例；grpc-common.md §9 修正清单逐条对应测试。

验收：eunit + proper 全绿。
