# M2 编译器前端（词法、语法、AST）

设计：[protoc.md](../designs/protoc.md) §3、§4

- ☐ **M2-01** `bpc_scan`：全部 token 种类、字符串转义（八进制、`\x`、`\u`、`\U`）、相邻字符串拼接、数值原文保留、注释旁路、位置信息。
- ☐ **M2-02** `bpc_parse` 顶层：syntax / edition、package、import（none、public、weak、option）、option、空语句；按语法版本检查允许的写法（protoc.md §4.1 表）。
- ☐ **M2-03** message 体：字段（标签规则因版本而异）、map、oneof、group（proto2）、嵌套定义、extensions（含 declaration）、reserved（字符串或标识符因版本而异）、`export` / `local`。
- ☐ **M2-04** enum、service / rpc（stream）、extend。
- ☐ **M2-05** 选项值：标量、标识符、负数、inf / nan、聚合值（交给 `bpc_textfmt` 解析成 AST）。
- ☐ **M2-06** `bpc_textfmt` 子集：字段、嵌套消息、列表、`[ext]` 键、`Any` 展开写法、注释、`:` 可省略的规则。
- ☐ **M2-07** 错误报告：`file:line:col`；同一文件内尽量继续解析，收集多个错误（以语句为单位做错误恢复）。
- ☐ **M2-08** 语料测试：protobuf 主干 `src/google/protobuf/**/*.proto`、`editions/golden`、`conformance/test_protos`、grpc-proto 全部 .proto，解析不报错；另写一组每种非法写法一条的负面用例。

验收：语料全部解析通过；负面用例的错误信息与位置正确。
