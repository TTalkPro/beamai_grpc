#!/usr/bin/env bash
# protobuf conformance（tasks/M5-json-conformance.md）。
#
#   scripts/conformance.sh build   拉 protobuf v$PB_VERSION 源码，在 docker 里用 cmake（abseil、jsoncpp 由 cmake 现拉）
#                                  构建 conformance_test_runner，放到 $REFS/bin
#   scripts/conformance.sh run     生成被测程序（beamai_conformance），跑 binary + JSON 套件
#                                  （带 --enforce_recommended；失败清单
#                                  test/conformance/failure_list.txt，每条写理由）
#
# runner 与 protoc 同一版本（36.2）；test_messages_*.proto 也取自这份源码。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REFS="${BEAMAI_GRPC_REFS:-$HOME/.cache/beamai_grpc-refs}"
PB_VERSION="36.2"
SRC="$REFS/protobuf-v$PB_VERSION"
RUNNER="$REFS/bin/conformance_test_runner-$PB_VERSION"
IMAGE="${CONFORMANCE_IMAGE:-docker.1ms.run/library/debian:trixie}"

build() {
  if [ ! -d "$SRC/.git" ]; then
    git clone -q --depth 1 --branch "v$PB_VERSION" --recurse-submodules --shallow-submodules \
      https://github.com/protocolbuffers/protobuf "$SRC"
  fi
  mkdir -p "$REFS/bin" "$REFS/conformance-build"
  docker run --rm -u 0 \
    -v "$SRC":/src:ro -v "$REFS/conformance-build":/build -v "$REFS/bin":/out \
    "$IMAGE" bash -euc "
      export DEBIAN_FRONTEND=noninteractive; apt-get update -qq && apt-get install -y -qq --no-install-recommends cmake g++ ninja-build git ca-certificates >/dev/null
      cmake -S /src -B /build -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -Dprotobuf_BUILD_CONFORMANCE=ON -Dprotobuf_BUILD_TESTS=OFF \
        -Dprotobuf_ABSL_PROVIDER=module -Dprotobuf_JSONCPP_PROVIDER=module \
        -Dprotobuf_INSTALL=OFF -Dprotobuf_BUILD_SHARED_LIBS=OFF >/dev/null
      cmake --build /build --target conformance_test_runner -j\$(nproc)
      cp /build/conformance_test_runner /out/conformance_test_runner-$PB_VERSION
      chown $(id -u):$(id -g) /out/conformance_test_runner-$PB_VERSION
      chown -R $(id -u):$(id -g) /build"
  echo "$RUNNER"
}

run() {
  [ -x "$RUNNER" ] || { echo "先跑 scripts/conformance.sh build" >&2; exit 1; }
  cd "$ROOT"
  rebar3 as test compile >/dev/null
  local testee="$ROOT/_build/test/conformance/beamai_conformance"
  erl -noshell -pa _build/test/lib/*/ebin -pa _build/test/lib/*/test \
    -eval "beamai_conformance:build(\"$SRC\", \"$testee\"), halt()."
  local list="$ROOT/test/conformance/failure_list.txt"
  local text_list="$ROOT/test/conformance/text_format_failure_list.txt"
  set +e
  "$RUNNER" --failure_list "$list" --text_format_failure_list "$text_list" --output_dir "$ROOT/_build/test/conformance" \
    --maximum_edition 2024 --enforce_recommended "$testee"
  local rc=$?
  set -e
  return $rc
}

case "${1:-}" in
  build) build ;;
  run) run ;;
  *) echo "用法：$0 build | run" >&2; exit 2 ;;
esac
