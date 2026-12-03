# beamai_protoc

.proto 编译器：proto2、proto3、Edition 2023/2024，输出 Erlang 模块。

设计：[protoc.md](../../designs/protoc.md)

API：`beamai_protoc:compile_file/2`、`compile_files/2`、`parse/2`。

命令行：`rebar3 escriptize` 后 `_build/default/bin/beamai_protoc -I proto --erl_out=src proto/foo.proto`，
`--help` 看全部参数。

protoc 插件：

```sh
rebar3 escriptize
protoc -I proto --plugin=protoc-gen-beamai=_build/default/bin/beamai_protoc \
  --beamai_out=grpc=both:src proto/helloworld.proto
```
