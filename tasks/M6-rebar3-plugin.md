# M6 rebar3 插件

设计：[rebar3-plugin.md](../designs/rebar3-plugin.md)

- ☑ **M6-01** provider `protobuf compile`：读取 `beamai_protoc` 配置，伞库下逐 app 处理；输出到 `src/pb` / `include`。
- ☑ **M6-02** 增量编译与清单（mtime、传递 import、选项哈希、插件版本）。
- ☑ **M6-03** `protobuf clean`（按清单删除）、`protobuf descriptor`。
- ☑ **M6-04** include 路径：内置 `beamai_protobuf/priv/proto` + 每个 dep 的 `priv/proto`。
- ☑ **M6-05** gRPC 桩生成：`<pkg>_<svc>_bhvr`、`<pkg>_<svc>_client`（依赖 M8 / M9 的 API 定稿；先生成，接口按设计稿，M8 / M9 落地后再对齐）。
- ☑ **M6-06** 示例工程 `examples/helloworld`（独立 rebar3 项目，以 `_checkouts` 或 git_subdir 引用插件），CI 里跑 `rebar3 compile`。
- ☑ **M6-07** escript `beamai_protoc`（命令行，protoc.md §9）。

验收：示例工程从干净状态编译通过；改动被 import 的 .proto 后能触发增量重编；clean 只删生成物。

## 结果（2026-12-03）

- provider（M6-01/03）：`rebar3 protobuf compile [--force]`、`clean`、`descriptor [--output]`
  （`rbg_prv_*`，取配置和打日志）；核心在 `rbg_compile`（不调 rebar3 API，可直接测）。作为
  `compile` 的 pre 钩子时只处理当前 app，单独运行时处理全部项目 app。
- 增量（M6-02）：清单 `_build/<profile>/beamai_protoc/<app>.manifest` 记插件版本、选项哈希
  （含编译器版本）、每个 .proto 的输出与传递 import 的**内容哈希**。与设计稿的两处差别：
  用内容哈希代替 mtime（秒级 mtime 在同一秒内修改会漏判）；需要重编时整个 app 一起编（不按
  import 连通分量拆，同一次编译共享解析结果，实现也简单）。不再产生的旧输出、.proto 删掉
  后的输出会被删除；clean 只删清单里的文件，输出目录空了才删目录。
- include 路径（M6-04）：`include_paths`（缺省同 `protos`）→ 各依赖的 `priv/proto` → 内置
  `beamai_protobuf/priv/proto`。
- gRPC 桩（M6-05）：编译器的 `bpc_gen_grpc`（`beamai_protoc` 选项 `grpc`），插件缺省两个都生成。
  `<pkg>_<svc>_bhvr`：callback 按 grpc-server.md §4，另导出 `service/0`、`pb_module/0`；
  `<pkg>_<svc>_client`：unary / server streaming 是 `F(Ch, Req [, Opts])`，client streaming /
  bidi 是 `F(Ch [, Opts])`，转调 `bgc`，方法元数据写成字面量（带 `pb_module`）。M8 / M9 落地
  后按实际 API 再对齐。
- 示例（M6-06）：`examples/helloworld`（`_checkouts` 软链到 `apps/` 下三个 app，插件也从
  `_checkouts` 加载）。`scripts/check-examples.sh` 做验收：干净状态编译、无改动不重新生成、
  改被 import 的 .proto 触发重编、示例代码跑通、clean 只删生成物。仓库还没有 CI 配置，CI
  建好后跑这个脚本。
- escript（M6-07）：`rebar3 escriptize` → `_build/default/bin/beamai_protoc`（`beamai_protoc_cli`）；
  参数 `-I` / `--proto_path`、`--erl_out`、`--hrl_out`、`--grpc_out`、`--descriptor_set_out`、
  `--module_name*`、`--oneof`、`--no_json`、`--no_unknown`、`--experimental_editions`、
  `--fatal_warnings`；内置 .proto 经 `escript_incl_extra` 进归档，启动时解到用户缓存目录。
  示例的 descriptor 与 protoc 36.2 逐字节相同。
- rebar3 自身的模块：xref 用 `xref_ignores` 忽略；dialyzer 读不到 rebar3 归档里的 beam，
  四个 provider 薄封装用 `exclude_mods` 排除，`rbg_compile` 照常分析。
- 测试：ct `rbg_compile_SUITE` 10 个（生成、增量、只被 import 的文件改动、选项改动、.proto 删除、
  clean、descriptor、依赖 priv/proto、错误、无 .proto）；`bpc_cli_SUITE` 6 个（命令行、桩的
  callback / 导出 / 方法元数据 / 对 bgc 的调用形状）。
- `rebar3 check` 通过：xref、dialyzer 无告警，eunit 90/90，ct 58/58；`scripts/check-examples.sh` 通过。
