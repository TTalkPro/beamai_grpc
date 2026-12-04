# beamai_protoc

.proto 编译器：proto2、proto3、Edition 2023/2024，输出 Erlang 模块。

设计：[protoc.md](../../designs/protoc.md)

API：`beamai_protoc:compile_file/2`、`compile_files/2`、`parse/2`。

命令行：`rebar3 escriptize` 后 `_build/default/bin/beamai_protoc -I proto --erl_out=src proto/foo.proto`，
`--help` 看全部参数。

消息表示：缺省 `maps`；`--msg_format=records` 生成 Erlang record（`-record('pkg.Msg', {...})`，
在公共 API 边界与 map 互转，未知字段 / 扩展分别在 `'$unknown'` / `'$extensions'` 字段里），
`--msg_format=native_records` 生成 Erlang 实验语法的 native record（`-record #'pkg.Msg'{}`；
实验功能：OTP 28 编译不了，也还没有在实现了 EEP 79 的 OTP 上验证过）。

protoc 插件：escript 以 `protoc-gen-beamai` 的名字运行时进插件模式（`rebar3 escriptize` 会建好软链
`_build/default/bin/protoc-gen-beamai`；也可以设 `BEAMAI_PROTOC_PLUGIN=1`）。插件声明支持
proto3 `optional` 与 editions（`EDITION_PROTO2` ～ `EDITION_2026`）。

```sh
rebar3 escriptize
protoc -I proto --plugin=protoc-gen-beamai=_build/default/bin/protoc-gen-beamai \
  --beamai_out=grpc=both:src proto/helloworld.proto
```
