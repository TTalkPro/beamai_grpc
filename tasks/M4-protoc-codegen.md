# M4 代码生成（maps）+ 自举

设计：[protoc.md](../designs/protoc.md) §8，[protobuf-runtime.md](../designs/protobuf-runtime.md) §3、§4

- ☐ **M4-01** `bpc_gen_erl` 总控：模块命名（by_file / by_package、前后缀、冲突报错）、文件头、`erl_syntax` 构造 + `erl_prettypr` 输出、`.hrl`（类型、枚举宏）。
- ☐ **M4-02** `bpc_gen_types`：每个消息、枚举的 `-type`，所有导出函数的 `-spec`。
- ☐ **M4-03** `bpc_gen_encode`：存在性、packed / expanded、DELIMITED、map、oneof（tagged / flat）、未知字段、确定性编码选项。
- ☐ **M4-04** `bpc_gen_decode`：二进制匹配循环、packed 与 expanded 都接受、wire type 不符时当未知字段、closed 枚举未知值进 `'$unknown'`、UTF-8 校验、深度上限、singular message 字段合并、required 检查。
- ☐ **M4-05** `bpc_gen_merge`、`bpc_gen_verify`。
- ☐ **M4-06** `bpc_gen_introspect`：`file_name`、`package`、`message_names`、`enum_*`、`descriptor/0`、`dependencies/0`、`services/0`、`service/1`、`extensions/0`。
- ☐ **M4-07** 运行时：`bpb_registry`（惰性扫描 + 显式注册）、`bpb_ext`（扩展惰性解码）、`bpb_descriptor`。
- ☐ **M4-08** 自举：生成 `google_protobuf_descriptor_pb` 与全部 WKT 模块，提交进 `beamai_protobuf/src`；`scripts/bootstrap.sh` 重新生成并检查一致；M3-08 的对拍工具改用自己的 descriptor 模块。
- ☐ **M4-09** 与 gpb 对拍：同一组 proto2/proto3 文件，随机消息双向编解码，结果一致（PropEr 生成器按 IR 构造消息）。
- ☐ **M4-10** 基准：unittest_enormous_descriptor 的生成时间与 beam 大小；与 gpb 生成代码比较编解码吞吐，记录到 `designs/bench-protobuf.md`。

验收：自举一致；gpb 对拍全绿；`rebar3 check` 全绿（包括生成代码的 dialyzer）。
