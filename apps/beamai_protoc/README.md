# beamai_protoc

[English](README.en.md) | 中文

.proto 编译器：proto2、proto3、Edition 2023/2024（2026 缺省开），输出 Erlang 模块。

设计：[protoc.md](../../designs/protoc.md)

API：`beamai_protoc:compile_file/2`、`compile_files/2`、`parse/2`。

命令行：`rebar3 escriptize` 后 `_build/default/bin/beamai_protoc -I proto --erl_out=src proto/foo.proto`，
`--help` 看全部参数。

消息表示：缺省 `maps`；`--msg_format=records` 生成 Erlang record（`-record('pkg.Msg', {...})`，
在公共 API 边界与 map 互转），`--msg_format=native_records` 生成 Erlang 实验语法的 native record
（`-record #pkg.Msg{}`，需要支持该语法的 OTP）。

protoc 插件：

```sh
rebar3 escriptize
protoc -I proto --plugin=protoc-gen-beamai=_build/default/bin/beamai_protoc \
  --beamai_out=grpc=both:src proto/helloworld.proto
```
