# M1 protobuf 运行时 wire 原语

设计：[protobuf-runtime.md](../designs/protobuf-runtime.md) §2、§6

- ☑ **M1-01** `bpb_wire`：varint（无符号、int32 负数 10 字节）、zigzag32/64、fixed32/64、sfixed、float/double（inf、-inf、nan、-0.0）、tag 编解码。
- ☑ **M1-02** `bpb_wire`：长度前缀、按 wire type 跳过字段（含嵌套 group、深度上限）、packed 解码（各标量类型）。
- ☑ **M1-03** `bpb_utf8` 校验。
- ☑ **M1-04** 解码错误的统一形状 `error({protobuf_decode, Reason, Context})`。
- ☑ **M1-05** `bpb_unknown`：遍历、按字段号取、丢弃。
- ☑ **M1-06** PropEr：全部原语的往返测试与边界值；varint 超过 10 字节、截断输入都要报对应错误。

验收：eunit + proper 全绿；dialyzer 无告警。

## 结果（2026-12-02）

- 模块：`bpb_wire`（varint、zigzag、tag、长度前缀、float/double、标量、packed、`split_field` / `skip_field`）、`bpb_utf8`、`bpb_unknown`。
- 错误形状：解码 `error({protobuf_decode, Reason, Context})`，编码 `error({protobuf_encode, Reason, Context})`，Context 为 map。门面 `beamai_protobuf:decode/2` 转 `{error, _}` 留到 M4。
- 行为取舍（与 C++ 一致）：varint 第 10 字节超出 64 位的高位丢弃；int32 / uint32 / sint32 解码取低 32 位；任意 NaN 位模式解成 `nan`，编码 nan 用规范 quiet NaN；超出 float32 范围的有限值编码成 ±inf；整数可作为 float / double 的值。
- 测试：eunit 31 条（含 encoding.md 的例子）+ PropEr 9 条性质 × 1000 例。标量和 packed 的编码字节与 gpb 解释式编码逐字节一致，gpb 编出的字节我们解回原值；字段的任何严格前缀都报 protobuf_decode 错误。
- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 40/40。
