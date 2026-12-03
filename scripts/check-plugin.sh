#!/usr/bin/env bash
# protoc 插件验收：用 protoc 36.2 真正调用 protoc-gen-beamai，生成消息代码 + 两种 gRPC 桩。
#   scripts/check-plugin.sh
# protoc 可用环境变量 PROTOC 覆盖（缺省用 scripts/fetch-refs.sh 缓存的发行包）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROTOC="${PROTOC:-$HOME/.cache/beamai_grpc-refs/bin/protoc}"
cd "$ROOT"

rebar3 escriptize >/dev/null
PLUGIN="$ROOT/_build/default/bin/beamai_protoc"
[ -x "$PROTOC" ] || PROTOC="$(command -v protoc)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/beamai-plugin.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/bp.proto" <<'PROTO'
syntax = "proto3";
package bp;
message M { string name = 1; }
service S { rpc Unary(M) returns (M); }
PROTO

"$PROTOC" -I "$TMP" --plugin=protoc-gen-beamai="$PLUGIN" \
  --beamai_out=grpc=both,no_json:"$TMP" "$TMP/bp.proto"

for f in bp_pb.erl bp_pb.hrl bp_s_bhvr.erl bp_s_client.erl; do
  [ -s "$TMP/$f" ] || { echo "FAIL: 缺 $f"; exit 1; }
done
if grep -qE '\b(from_json|to_json)\b' "$TMP/bp_pb.erl"; then
  echo "FAIL: no_json 没生效"
  exit 1
fi
grep -q '由 beamai_protoc 从 bp.proto 生成' "$TMP/bp_pb.erl" || { echo "FAIL: UTF-8 被插件协议破坏"; exit 1; }
erlc -o "$TMP" "$TMP"/*.erl
echo "protoc plugin: OK"
