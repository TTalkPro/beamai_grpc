# M2 编译器前端（词法、语法、AST）

设计：[protoc.md](../designs/protoc.md) §3、§4

- ☑ **M2-01** `bpc_scan`：全部 token 种类、字符串转义（八进制、`\x`、`\u`、`\U`）、相邻字符串拼接、数值原文保留、注释旁路、位置信息。
- ☑ **M2-02** `bpc_parse` 顶层：syntax / edition、package、import（none、public、weak、option）、option、空语句；按语法版本检查允许的写法（protoc.md §4.1 表）。
- ☑ **M2-03** message 体：字段（标签规则因版本而异）、map、oneof、group（proto2）、嵌套定义、extensions（含 declaration）、reserved（字符串或标识符因版本而异）、`export` / `local`。
- ☑ **M2-04** enum、service / rpc（stream）、extend。
- ☑ **M2-05** 选项值：标量、标识符、负数、inf / nan、聚合值（交给 `bpc_textfmt` 解析成 AST）。
- ☑ **M2-06** `bpc_textfmt` 子集：字段、嵌套消息、列表、`[ext]` 键、`Any` 展开写法、注释、`:` 可省略的规则。
- ☑ **M2-07** 错误报告：`file:line:col`；同一文件内尽量继续解析，收集多个错误（以语句为单位做错误恢复）。
- ☑ **M2-08** 语料测试：protobuf 主干 `src/google/protobuf/**/*.proto`、`editions/golden`、`conformance/test_protos`、grpc-proto 全部 .proto，解析不报错；另写一组每种非法写法一条的负面用例。

验收：语料全部解析通过；负面用例的错误信息与位置正确。

## 结果（2026-12-02）

- 模块：`bpc_diag`（诊断形状与 `file:line:col: error: msg` 格式）、`bpc_scan`、`bpc_parse`、`bpc_textfmt`。AST 形状更新进 designs/protoc.md §4.2：body 保持源码顺序。
- 行为照 protoc 的 tokenizer.cc / parser.cc，错误信息尽量用 protoc 的原文。
- 测试：
  - eunit：`bpc_scan_tests` 13 条、`bpc_parse_tests` 23 条，覆盖各种语法版本限制的负面用例和错误恢复。
  - ct `bpc_corpus_SUITE`：
    - `parse_all`：参考资料里 232 个 .proto（protobuf 主干、grpc-proto、googleapis/google/rpc）全部解析通过。
    - `shape_vs_protoc`：protoc 36.2 能编的 207 个文件，AST 与 protoc 的 FileDescriptorProto 在结构上逐项一致（消息、字段名 / 号 / 标量类型、oneof、枚举值、扩展、rpc 及流标志、保留范围 / 名字、扩展范围）。
    - protoc 拒绝的 22 个都是 sparse checkout 缺 import（Go / Java / Ruby 的特性 proto）或 edition 2026。
    - edition UNSTABLE 的 3 个不比，因为 protoc 36.2 会把 int32 报成 sfixed32，上游语义还在变。
- 修过的问题：`1e`（指数缺数字）原先被静默吞掉，现在报错。
- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 76/76，ct 2/2。
