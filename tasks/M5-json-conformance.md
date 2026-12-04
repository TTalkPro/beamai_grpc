# M5 JSON 映射 + conformance

设计：[protobuf-runtime.md](../designs/protobuf-runtime.md) §5、§7

- ☑ **M5-01** `bpc_gen_json` + `bpb_json`：字段名规则、int64 用字符串、浮点特殊值、bytes 的 base64、枚举、map、oneof、选项（emit_defaults / use_proto_names / enum_as_int / ignore_unknown）。
- ☑ **M5-02** WKT 的 JSON 特殊格式：Timestamp、Duration、Struct / Value / ListValue、Wrappers、FieldMask、Empty、Any。
- ☑ **M5-03** `bpb_wkt` 帮助函数。
- ☑ **M5-04** conformance runner：在 docker 里用 cmake（`-Dprotobuf_BUILD_CONFORMANCE=ON`）构建 `conformance_test_runner`，脚本 `scripts/conformance.sh`；实现 `test/conformance/beamai_conformance` escript（stdin/stdout 协议）。
- ☑ **M5-05** 跑 binary + JSON 套件（proto2、proto3、edition2023），失败清单写进 `test/conformance/failure_list.txt`，逐条清零。text format 套件不跑（不在范围内；M12 补上文本格式后也跑，909 个全过，见 tasks/M12-later.md）。

验收：conformance 的 binary 与 JSON 部分 failure_list 为空，或只剩已记录理由的项。

## 结果（2026-12-03）

- 结构：JSON 是冷路径。生成模块（`bpc_gen_json`）只导出 `to_json/2,3`、`from_json/2,3` 和字段
  元数据 `'$json'/1`（字段名、json 名、类型、存在性、oneof；扩展各有一条），映射规则全在运行时
  `bpb_json`（含 WKT 特殊格式、Any、扩展的 `"[pkg.ext]"` 键）。原计划的 `bpc_gen_json` 生成完整
  编解码函数，改成元数据 + 运行时，生成代码小，规则只有一份。编译选项 `{json, false}` 关掉。
- `from_json` 先构造出字段，再经二进制往返一次，结果与 `decode_msg` 同形（隐式存在性补零值等）。
- `bpb_json:decode/1` 用 stdlib `json`，`null` 取原子 `null`，对象键重复、尾部多余内容报错。
- `bpb_wkt`（M5-03）：Timestamp ↔ 系统时间 / datetime / RFC 3339、Duration ↔ 时长 / 文本、
  Struct / Value ↔ JSON 形状的项、FieldMask 路径转换。
- conformance（M5-04/05）：`scripts/conformance.sh build` 在 docker（debian:trixie）里用 cmake
  构建 protobuf v36.2 的 `conformance_test_runner`；`run` 生成被测程序 `beamai_conformance`
  （`apps/beamai_protoc/test/beamai_conformance.erl`，stdin/stdout 协议）并跑套件。
  测试消息：proto2、proto3、editions 的 proto2 / proto3、edition2023、edition UNSTABLE。
  结果：binary + JSON 5648 个全过（带 `--enforce_recommended`）；失败清单只有 1 条 Recommended：
  string 扩展的 UTF-8 校验因扩展惰性解码推迟到 `bpb_ext:get`（理由写在清单里）。text format
  套件 909 个回 skipped（不在范围内）。ct `bpc_json_SUITE` 的 `conformance` 用例在 runner
  已构建时跑同样的套件，否则跳过。
- 对齐中改正的二进制解码问题：tag 最多 5 字节、字段号不超过 2^29-1（`'$dtag'`）。
- 语义用例：ct `bpc_json_SUITE` 13 个（四个选项、名字、标量、枚举、map / list、oneof flat、扩展、
  WKT、Any、错误、`ignore_unknown`、`bpb_wkt`、门面、conformance）。
- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 90/90，ct 42/42。
