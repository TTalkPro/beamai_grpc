# M6 rebar3 插件

设计：[rebar3-plugin.md](../designs/rebar3-plugin.md)

- ☐ **M6-01** provider `protobuf compile`：读取 `beamai_protoc` 配置，伞库下逐 app 处理；输出到 `src/pb` / `include`。
- ☐ **M6-02** 增量编译与清单（mtime、传递 import、选项哈希、插件版本）。
- ☐ **M6-03** `protobuf clean`（按清单删除）、`protobuf descriptor`。
- ☐ **M6-04** include 路径：内置 `beamai_protobuf/priv/proto` + 每个 dep 的 `priv/proto`。
- ☐ **M6-05** gRPC 桩生成：`<pkg>_<svc>_bhvr`、`<pkg>_<svc>_client`（依赖 M8 / M9 的 API 定稿；先生成，接口按设计稿，M8 / M9 落地后再对齐）。
- ☐ **M6-06** 示例工程 `examples/helloworld`（独立 rebar3 项目，以 `_checkouts` 或 git_subdir 引用插件），CI 里跑 `rebar3 compile`。
- ☐ **M6-07** escript `beamai_protoc`（命令行，protoc.md §9）。

验收：示例工程从干净状态编译通过；改动被 import 的 .proto 后能触发增量重编；clean 只删生成物。
