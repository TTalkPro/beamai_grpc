# M5 JSON 映射 + conformance

设计：[protobuf-runtime.md](../designs/protobuf-runtime.md) §5、§7

- ☐ **M5-01** `bpc_gen_json` + `bpb_json`：字段名规则、int64 用字符串、浮点特殊值、bytes 的 base64、枚举、map、oneof、选项（emit_defaults / use_proto_names / enum_as_int / ignore_unknown）。
- ☐ **M5-02** WKT 的 JSON 特殊格式：Timestamp、Duration、Struct / Value / ListValue、Wrappers、FieldMask、Empty、Any。
- ☐ **M5-03** `bpb_wkt` 帮助函数。
- ☐ **M5-04** conformance runner：在 docker 里用 cmake（`-Dprotobuf_BUILD_CONFORMANCE=ON`）构建 `conformance_test_runner`，脚本 `scripts/conformance.sh`；实现 `test/conformance/beamai_conformance` escript（stdin/stdout 协议）。
- ☐ **M5-05** 跑 binary + JSON 套件（proto2、proto3、edition2023），失败清单写进 `test/conformance/failure_list.txt`，逐条清零。text format 套件不跑（不在范围内）。

验收：conformance 的 binary 与 JSON 部分 failure_list 为空，或只剩已记录理由的项。
