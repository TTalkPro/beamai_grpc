# beamai_protobuf

[English](README.en.md) | 中文

protobuf 运行时。生成的代码只依赖本 app；本 app 不依赖第三方库。

包括 wire 格式、descriptor 注册表、扩展、JSON 映射（`bpb_json`）、text format（`bpb_text`）与 WKT 帮助函数；
门面 `beamai_protobuf`（`to_json` / `from_json`、`to_text` / `from_text` 等）。

设计：[protobuf-runtime.md](../../designs/protobuf-runtime.md)
