#!/usr/bin/env bash
# protoc 插件验收：用 protoc 36.2 真正调用 protoc-gen-beamai，生成消息代码 + 两种 gRPC 桩；
# proto3 optional 与 editions 文件（插件必须声明 supported_features）与直接编译逐字节一致；
# records 格式的输出在 warnings_as_errors 下能编译；插件模式只能显式进入。
#   scripts/check-plugin.sh
# protoc 可用环境变量 PROTOC 覆盖（缺省用 scripts/fetch-refs.sh 缓存的发行包）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROTOC="${PROTOC:-$HOME/.cache/beamai_grpc-refs/bin/protoc}"
cd "$ROOT"

rebar3 escriptize >/dev/null
CLI="$ROOT/_build/default/bin/beamai_protoc"
# rebar3 escriptize 的 post_hook 建的软链；protoc 按名字找 protoc-gen-<插件名>
PLUGIN="$ROOT/_build/default/bin/protoc-gen-beamai"
[ -x "$PROTOC" ] || PROTOC="$(command -v protoc)"
[ -L "$PLUGIN" ] || { echo "FAIL: 缺软链 $PLUGIN"; exit 1; }
EBIN="$ROOT/_build/default/lib/beamai_protobuf/ebin"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/beamai-plugin.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

cat > "$TMP/bp.proto" <<'PROTO'
syntax = "proto3";
package bp;
message M { string name = 1; }
service S { rpc Unary(M) returns (M); }
PROTO

"$PROTOC" -I "$TMP" --plugin=protoc-gen-beamai="$PLUGIN" \
  --beamai_out=grpc=both,no_json:"$TMP" "$TMP/bp.proto"

for f in bp_pb.erl bp_pb.hrl bp_s_bhvr.erl bp_s_client.erl; do
  [ -s "$TMP/$f" ] || fail "缺 $f"
done
if grep -qE '\b(from_json|to_json)\b' "$TMP/bp_pb.erl"; then
  fail "no_json 没生效"
fi
grep -q '由 beamai_protoc 从 bp.proto 生成' "$TMP/bp_pb.erl" || fail "UTF-8 被插件协议破坏"
erlc -o "$TMP" "$TMP"/*.erl

# grpc=server,client（参数按逗号分段，client 单独成段）
mkdir "$TMP/sc"
"$PROTOC" -I "$TMP" --plugin=protoc-gen-beamai="$PLUGIN" \
  --beamai_out=grpc=server,client:"$TMP/sc" "$TMP/bp.proto"
for f in bp_s_bhvr.erl bp_s_client.erl; do
  [ -s "$TMP/sc/$f" ] || fail "grpc=server,client 缺 $f"
done

# proto3 optional、editions 2023 / 2024 / 2026：protoc 只在插件声明了 supported_features 时才调用；
# 结果与直接编译逐字节一致
mkdir -p "$TMP/feat" "$TMP/feat-plugin" "$TMP/feat-cli"
cat > "$TMP/feat/opt3.proto" <<'PROTO'
syntax = "proto3";
package opt3;
message M { optional int32 a = 1; optional string s = 2; int32 b = 3; }
PROTO
for ed in 2023 2024 2026; do
  cat > "$TMP/feat/ed$ed.proto" <<PROTO
edition = "$ed";
package ed$ed;
message M { int32 a = 1; string s = 2 [features.field_presence = IMPLICIT]; repeated int32 r = 3; }
PROTO
done
FEAT=(opt3.proto ed2023.proto ed2024.proto ed2026.proto)
(cd "$TMP/feat" && "$PROTOC" -I . --plugin=protoc-gen-beamai="$PLUGIN" \
  --beamai_out="$TMP/feat-plugin" "${FEAT[@]}")
(cd "$TMP/feat" && "$CLI" -I . --erl_out="$TMP/feat-cli" "${FEAT[@]}")
diff -r "$TMP/feat-cli" "$TMP/feat-plugin" >/dev/null || fail "proto3 optional / editions 插件输出与直接编译不一致"

# records：输出在 warnings_as_errors 下能编译
mkdir -p "$TMP/rec"
cat > "$TMP/rec/rec.proto" <<'PROTO'
syntax = "proto3";
package rec;
enum Color { RED = 0; GREEN = 1; }
message Node {
  int32 id = 1;
  optional string label = 2;
  Node parent = 3;
  repeated Node children = 4;
  map<string, Node> by_name = 5;
  Color color = 6;
  repeated Color colors = 7;
  oneof choice { Node on = 8; string os = 9; }
}
PROTO
"$PROTOC" -I "$TMP/rec" --plugin=protoc-gen-beamai="$PLUGIN" \
  --beamai_out=msg_format=records:"$TMP/rec" "$TMP/rec/rec.proto"
erlc -Werror -pa "$EBIN" -o "$TMP/rec" "$TMP/rec/rec_pb.erl"

# 插件模式只能显式进入：没有参数、stdin 是空管道时照常报缺输入文件
set +e
OUT="$(: | "$CLI" 2>&1)"
RC=$?
set -e
[ "$RC" -eq 2 ] || fail "无参数 + 管道 stdin 应退出 2，实际 $RC"
grep -q 'Missing input file' <<<"$OUT" || fail "无参数 + 管道 stdin 没报 Missing input file"

echo "protoc plugin: OK"
