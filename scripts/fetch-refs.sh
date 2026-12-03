#!/usr/bin/env bash
# 拉取参考资料到 ~/.cache/beamai_grpc-refs（固定 commit），并补齐：
#   - googleapis 的 google/rpc/*.proto（status、code、error_details）
#   - protoc 官方 release 二进制（只给测试对拍用）
# 用法：scripts/fetch-refs.sh [--with-protoc]
set -euo pipefail

REFS="${BEAMAI_GRPC_REFS:-$HOME/.cache/beamai_grpc-refs}"
PROTOC_VERSION="36.2"
mkdir -p "$REFS"

# 名字|URL|commit|sparse 路径（空 = 全量）
REPOS=(
  "gpb|https://github.com/tomas-abrahamsson/gpb|bb888b0147244a1b65604774bc6f1f7954d581d3|"
  "grpcbox|https://github.com/tsloughter/grpcbox|8a8de03f8894c08103b13e427569b0316f05cc4f|"
  "grpc-proto|https://github.com/grpc/grpc-proto|a0515b76877ff1298b0f430198043705a216541d|"
  "grpc|https://github.com/grpc/grpc|96687bc04e46376294c33373fd764bd34c5c54be|doc"
  "protobuf|https://github.com/protocolbuffers/protobuf|e5bed28d750c106809c00ab179f56ed5826474b0|src/google/protobuf conformance docs editions"
  "protocolbuffers.github.io|https://github.com/protocolbuffers/protocolbuffers.github.io|7712b0c36f911534ef07b755900aa142efc39b9f|"
  "googleapis|https://github.com/googleapis/googleapis|GOOGLEAPIS_COMMIT|google/rpc"
)
# googleapis 只用 google/rpc 下的 proto，固定到下面的 commit。
GOOGLEAPIS_COMMIT="${GOOGLEAPIS_COMMIT:-8f60d7781bea4ed71eac768811dc11e19f9bc6dd}"

fetch_repo() {
  local name="$1" url="$2" commit="$3" sparse="$4" dir="$REFS/$1"
  if [ ! -d "$dir/.git" ]; then
    git clone -q --filter=blob:none --no-checkout "$url" "$dir"
    if [ -n "$sparse" ]; then
      # shellcheck disable=SC2086
      git -C "$dir" sparse-checkout set $sparse
    fi
  fi
  if [ -z "$commit" ]; then
    git -C "$dir" fetch -q origin HEAD
    git -C "$dir" checkout -q FETCH_HEAD
  else
    if ! git -C "$dir" cat-file -e "$commit^{commit}" 2>/dev/null; then
      git -C "$dir" fetch -q origin "$commit"
    fi
    git -C "$dir" checkout -q "$commit"
  fi
  echo "$name $(git -C "$dir" rev-parse HEAD)"
}

for entry in "${REPOS[@]}"; do
  IFS='|' read -r name url commit sparse <<<"$entry"
  [ "$commit" = "GOOGLEAPIS_COMMIT" ] && commit="$GOOGLEAPIS_COMMIT"
  fetch_repo "$name" "$url" "$commit" "$sparse"
done

if [ "${1:-}" = "--with-protoc" ]; then
  bin="$REFS/bin"
  if [ ! -x "$bin/protoc-$PROTOC_VERSION" ]; then
    tmp="$(mktemp -d)"
    curl -fsSL -o "$tmp/protoc.zip" \
      "https://github.com/protocolbuffers/protobuf/releases/download/v$PROTOC_VERSION/protoc-$PROTOC_VERSION-linux-x86_64.zip"
    mkdir -p "$bin"
    (cd "$tmp" && unzip -q protoc.zip bin/protoc)
    mv "$tmp/bin/protoc" "$bin/protoc-$PROTOC_VERSION"
    ln -sf "protoc-$PROTOC_VERSION" "$bin/protoc"
    rm -rf "$tmp"
  fi
  "$bin/protoc" --version
fi
