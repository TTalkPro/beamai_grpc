#!/bin/sh
# 重新生成 beamai_protobuf 里自举的 descriptor / WKT 模块（designs/protoc.md §8.5），
# 以及 beamai_grpc 里的 google_rpc_*_pb（google.rpc.Status / error_details）与 grpc_binlog_v1_binarylog_pb、
# beamai_grpc_server 里的 grpc_health_v1_health_pb 与 grpc_reflection_*_reflection_pb。
#   scripts/bootstrap.sh          生成并覆盖 apps/beamai_protobuf/src/google_protobuf_*_pb.erl 与 apps/beamai_grpc/src/google_rpc_*_pb.erl 与 apps/beamai_grpc_server/src/grpc_*_pb.erl
#   scripts/bootstrap.sh --check  只比较，不一致时退出码 1（CI 用）
set -e
cd "$(dirname "$0")/.."
MODE=write
[ "$1" = "--check" ] && MODE=check
rebar3 compile >/dev/null
exec erl -noshell -pa _build/default/lib/*/ebin \
    -eval "bpc_bootstrap:main([\"$MODE\", \"apps/beamai_protobuf/src\", \"apps/beamai_grpc/src\", \"apps/beamai_grpc_server/src\"])"
