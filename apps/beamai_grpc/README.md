# beamai_grpc

[English](README.en.md) | 中文

gRPC 公共库：状态码、metadata、分帧、压缩、超时、编解码器，以及两边共用的 binary logging（`bg_binlog`）、
channelz（`bg_channelz`）、ORCA（`bg_orca`）。不碰网络。

设计：[grpc-common.md](../../designs/grpc-common.md)

模块一览见 `beamai_grpc` 的 moduledoc；`google_rpc_*_pb`、`grpc_*_pb`、`xds_*_pb` 由 `scripts/bootstrap.sh` 生成，不要手改。
