# M4 代码生成（maps）+ 自举

设计：[protoc.md](../designs/protoc.md) §8，[protobuf-runtime.md](../designs/protobuf-runtime.md) §3、§4

- ☑ **M4-01** `bpc_gen_erl` 总控：模块命名（by_file / by_package、前后缀、冲突报错）、文件头、`erl_syntax` 构造 + `erl_prettypr` 输出、`.hrl`（类型、枚举宏）。
- ☑ **M4-02** `bpc_gen_types`：每个消息、枚举的 `-type`，所有导出函数的 `-spec`。
- ☑ **M4-03** `bpc_gen_encode`：存在性、packed / expanded、DELIMITED、map、oneof（tagged / flat）、未知字段、确定性编码选项。
- ☑ **M4-04** `bpc_gen_decode`：二进制匹配循环、packed 与 expanded 都接受、wire type 不符时当未知字段、closed 枚举未知值进 `'$unknown'`、UTF-8 校验、深度上限、singular message 字段合并、required 检查。
- ☑ **M4-05** `bpc_gen_merge`、`bpc_gen_verify`。
- ☑ **M4-06** `bpc_gen_introspect`：`file_name`、`package`、`message_names`、`enum_*`、`descriptor/0`、`dependencies/0`、`services/0`、`service/1`、`extensions/0`。
- ☑ **M4-07** 运行时：`bpb_registry`（惰性扫描 + 显式注册）、`bpb_ext`（扩展惰性解码）、`bpb_descriptor`。
- ☑ **M4-08** 自举：生成 `google_protobuf_descriptor_pb` 与全部 WKT 模块，提交进 `beamai_protobuf/src`；`scripts/bootstrap.sh` 重新生成并检查一致；M3-08 的对拍工具改用自己的 descriptor 模块。
- ☑ **M4-09** 与 gpb 对拍：同一组 proto2/proto3 文件，随机消息双向编解码，结果一致（PropEr 生成器按 IR 构造消息）。
- ☑ **M4-10** 基准：unittest_enormous_descriptor 的生成时间与 beam 大小；与 gpb 生成代码比较编解码吞吐，记录到 `designs/bench-protobuf.md`。

验收：自举一致；gpb 对拍全绿；`rebar3 check` 全绿（包括生成代码的 dialyzer）。

## 结果（2026-12-03）

- 模块：`bpc_gen_erl`（总控：模型、模块命名、文本 → erl_scan / erl_parse → erl_prettypr）、
  `bpc_gen_types`、`bpc_gen_encode`、`bpc_gen_decode`、`bpc_gen_merge`、`bpc_gen_verify`、
  `bpc_gen_introspect`、`bpc_gen_helpers`（按用到的名字挑帮助函数，xref 无未用函数）、
  `bpc_gen_descriptor`（运行时保留级 descriptor）、`bpc_bootstrap`；对外 API `beamai_protoc`
  （`compile_file/2`、`compile_files/2`、`parse/2`、`format_error/1`，§9；命令行 escript 留给 M6）。
  M4-01 原计划用 `erl_syntax` 构造，实际改成生成文本再解析：可读性更好，输出同样经 erl_prettypr。
- 运行时（M4-07）：`bpb_registry`、`bpb_ext`、`bpb_descriptor`、门面 `beamai_protobuf`。
- 自举（M4-08）：11 个 `google_protobuf_*_pb` 提交在 `beamai_protobuf/src`；
  `scripts/bootstrap.sh --check` 重新生成后与提交版本一致。M3 的对拍工具 `bpc_protoc_ref`
  改用 `google_protobuf_descriptor_pb`；新增用例：语料 210 个文件的 `descriptor/0` 字节与 protoc 相同。
- 语义用例：ct `bpc_codegen_SUITE` 22 个（closed / open 枚举未知值、packed 与 expanded、
  wire type 不符、未知字段、深度、required、UTF-8、隐式存在性、int32 截断、合并、DELIMITED、
  确定性编码、oneof flat、merge / verify、扩展、descriptor 保留级、模块命名、错误、内省、API）。
- gpb 对拍（M4-09）：ct `bpc_gpb_SUITE`，`test/interop` 3 个文件，每个消息 300 个 PropEr 随机
  样本，四种组合解码结果相同。gpb 用 group 类型名作键（我们用字段名），比较时换名；
  group 不是 gpb 的独立消息，不单独测。
- 基准（M4-10）：[bench-protobuf.md](../designs/bench-protobuf.md)。beam 约 gpb 的一半；
  编码持平，解码 0.5～0.7 倍，改进方向记在 M12。
- `rebar3 check` 通过：xref、dialyzer 无告警（含生成代码），eunit 90/90，ct 29/29。
