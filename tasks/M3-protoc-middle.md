# M3 编译器中端（import、解析、选项、特性、校验、IR）

设计：[protoc.md](../designs/protoc.md) §5、§6、§7

- ☑ **M3-01** `bpc_imports`：查找路径、内置 `beamai_protobuf/priv/proto`、public 传递、`import option` 只限选项使用、weak（2024 前）、成环检测、未使用 import 警告。
- ☑ **M3-02** `bpc_symbols`：全限定名符号表、包符号、重名检测（含枚举值的 C++ 作用域规则）。
- ☑ **M3-03** `bpc_resolve`：类型引用解析（protoc 规则：找到第一段后不再往外层回退）、extend 目标与扩展号范围、extension declaration 校验、2024 符号可见性（export / local / default_symbol_visibility / STRICT 特例）。
- ☑ **M3-04** `bpc_options`：内置 `*Options` 按 descriptor.proto 做类型检查；自定义选项按扩展解释；点分路径；聚合值；`default` / `json_name` 伪选项；retention 剥离。
- ☑ **M3-05** `bpc_features`：从 descriptor.proto 现场算出 FeatureSetDefaults（含自定义特性扩展）；proto2/proto3 换算；继承链；targets / edition_introduced / removed / deprecated 校验；派生出的帮助属性。
- ☑ **M3-06** `bpc_validate`：protoc.md §6 全部规则，每条至少一个负面用例。
- ☑ **M3-07** `bpc_ir`：生成 FileDescriptorProto 形态的 map；map entry、group、DELIMITED、proto3 optional 合成 oneof、json_name 计算。
- ☑ **M3-08** 对拍工具：`test/descriptor_diff`，把我们的 IR 与 `protoc --descriptor_set_out --retain_options` 的结果解码后逐字段比较（M3 阶段还没有 descriptor 解码器，先用 gpb 生成的 descriptor 解码模块做临时比对；M4 自举后换成自己的）。
- ☑ **M3-09** 对拍语料：同 M2-08，全部一致；有差异的逐条分析，修代码或记入已知差异表。

验收：语料 IR 与 protoc 一致（已知差异表为空，或每条都有理由）。

## 结果（2026-12-02）

- 模块：`bpc_front`（照 protoc BuildFile 深度优先、阶段与闸门顺序相同）、`bpc_imports`、
  `bpc_ir`、`bpc_build`、`bpc_symbols`、`bpc_link`、`bpc_options`、`bpc_features`、
  `bpc_validate`、`bpc_locs`。原计划的 `bpc_resolve` 拆成 `bpc_build`（登记 + 同期检查）
  与 `bpc_link`（cross-link），对应 protoc 的两个阶段。
- 对拍语料（M3-08/09）：ct `bpc_middle_SUITE`，210 个文件的 descriptor 与
  `protoc --descriptor_set_out --retain_options` 逐字节相同；protoc 拒绝的 22 个我们也拒绝
  （缺 import / edition）。已知差异表为空。
- 负面用例（M3-06）：`test/neg/` 239 个用例（规则对照 `RULES.md`，期望输出由 `gen.sh` 用
  protoc 36.2 生成），ct `bpc_neg_SUITE` 逐行比对诊断与退出码，全部一致。唯一放宽：
  "Import X is unused." 警告在 protoc 里按哈希集合遍历，先后不确定，比较时排序。
- 行为对齐中发现并改正：proto3 的 `required` 改由校验阶段报（位置在类型上）；
  protoc 36.2 不限制 group 嵌套深度；同名的两个消息字段号按实例查重；map 字段在 cross-link
  前不带类型；`import` 自身时只报成环。
- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 90/90，ct 5/5。
