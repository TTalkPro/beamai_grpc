# M1 protobuf 运行时 wire 原语

设计：[protobuf-runtime.md](../designs/protobuf-runtime.md) §2、§6

- ☐ **M1-01** `bpb_wire`：varint（无符号、int32 负数 10 字节）、zigzag32/64、fixed32/64、sfixed、float/double（inf、-inf、nan、-0.0）、tag 编解码。
- ☐ **M1-02** `bpb_wire`：长度前缀、按 wire type 跳过字段（含嵌套 group、深度上限）、packed 解码（各标量类型）。
- ☐ **M1-03** `bpb_utf8` 校验。
- ☐ **M1-04** 解码错误的统一形状 `error({protobuf_decode, Reason, Context})`。
- ☐ **M1-05** `bpb_unknown`：遍历、按字段号取、丢弃。
- ☐ **M1-06** PropEr：全部原语的往返测试与边界值；varint 超过 10 字节、截断输入都要报对应错误。

验收：eunit + proper 全绿；dialyzer 无告警。
