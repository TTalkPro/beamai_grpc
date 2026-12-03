# Changelog

## Unreleased

- 伞库骨架：beamai_protobuf、beamai_protoc、rebar3_beamai_grpc、beamai_grpc、beamai_grpc_server、beamai_grpc_client。
- `scripts/fetch-refs.sh`：按固定 commit 拉取参考资料、google/rpc proto、protoc。
- beamai_protobuf：wire 原语 `bpb_wire`、UTF-8 校验 `bpb_utf8`、未知字段工具 `bpb_unknown`（M1）。
- beamai_protoc：词法 `bpc_scan`、语法 `bpc_parse`（proto2 / proto3 / Edition 2023 / 2024，错误恢复）、聚合值 `bpc_textfmt`、诊断 `bpc_diag`（M2）。
