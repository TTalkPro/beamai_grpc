# M3 编译器中端（import、解析、选项、特性、校验、IR）

设计：[protoc.md](../designs/protoc.md) §5、§6、§7

- ☐ **M3-01** `bpc_imports`：查找路径、内置 `beamai_protobuf/priv/proto`、public 传递、`import option` 只限选项使用、weak（2024 前）、成环检测、未使用 import 警告。
- ☐ **M3-02** `bpc_symbols`：全限定名符号表、包符号、重名检测（含枚举值的 C++ 作用域规则）。
- ☐ **M3-03** `bpc_resolve`：类型引用解析（protoc 规则：找到第一段后不再往外层回退）、extend 目标与扩展号范围、extension declaration 校验、2024 符号可见性（export / local / default_symbol_visibility / STRICT 特例）。
- ☐ **M3-04** `bpc_options`：内置 `*Options` 按 descriptor.proto 做类型检查；自定义选项按扩展解释；点分路径；聚合值；`default` / `json_name` 伪选项；retention 剥离。
- ☐ **M3-05** `bpc_features`：从 descriptor.proto 现场算出 FeatureSetDefaults（含自定义特性扩展）；proto2/proto3 换算；继承链；targets / edition_introduced / removed / deprecated 校验；派生出的帮助属性。
- ☐ **M3-06** `bpc_validate`：protoc.md §6 全部规则，每条至少一个负面用例。
- ☐ **M3-07** `bpc_ir`：生成 FileDescriptorProto 形态的 map；map entry、group、DELIMITED、proto3 optional 合成 oneof、json_name 计算。
- ☐ **M3-08** 对拍工具：`test/descriptor_diff`，把我们的 IR 与 `protoc --descriptor_set_out --retain_options` 的结果解码后逐字段比较（M3 阶段还没有 descriptor 解码器，先用 gpb 生成的 descriptor 解码模块做临时比对；M4 自举后换成自己的）。
- ☐ **M3-09** 对拍语料：同 M2-08，全部一致；有差异的逐条分析，修代码或记入已知差异表。

验收：语料 IR 与 protoc 一致（已知差异表为空，或每条都有理由）。
