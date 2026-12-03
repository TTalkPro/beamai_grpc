#!/usr/bin/env bash
# gRPC 互通测试（M11-03 / M11-04）。
#   test/interop/run.sh self        本仓 client → 本仓 server
#   test/interop/run.sh go-client   grpc-go interop client → 本仓 server
#   test/interop/run.sh go-server   本仓 client → grpc-go interop server
#   test/interop/run.sh             三种都跑
#   test/interop/run.sh build       只构建（_build/interop，基准脚本用）
# grpc-go 的 interop client / server 用 docker 里的 golang 编译（固定版本），二进制缓存在
# $BEAMAI_GRPC_REFS/interop-bin；proto 取自 $BEAMAI_GRPC_REFS/grpc-proto（scripts/fetch-refs.sh）。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
REFS="${BEAMAI_GRPC_REFS:-$HOME/.cache/beamai_grpc-refs}"
GRPC_GO_VERSION="${GRPC_GO_VERSION:-v1.72.0}"
GO_IMAGE="${GO_IMAGE:-golang:1.24}"
BIN="$REFS/interop-bin/grpc-go-$GRPC_GO_VERSION"
OUT="$ROOT/_build/interop"
CASES="empty_unary large_unary client_compressed_unary server_compressed_unary client_streaming
client_compressed_streaming server_streaming server_compressed_streaming ping_pong empty_stream
timeout_on_sleeping_server cancel_after_begin cancel_after_first_response status_code_and_message
special_status_message custom_metadata unimplemented_method unimplemented_service"
MODES="${1:-self go-client go-server}"

cd "$ROOT"
rebar3 compile >/dev/null
mkdir -p "$OUT"
erl -noshell -pa _build/default/lib/*/ebin -eval "
    Inc = \"$REFS/grpc-proto\",
    {ok, Rs} = beamai_protoc:compile_files([filename:join(Inc, F) || F <- [\"grpc/testing/test.proto\",
                                          \"grpc/testing/messages.proto\", \"grpc/testing/empty.proto\"]],
                                         [{out_erl, \"$OUT\"}, {include_paths, [Inc]},
                                          {module_name_prefix, \"grpc_testing_\"}]),
    Srcs = [E || #{erl := E} <- Rs] ++ [\"test/interop/bgi_server.erl\", \"test/interop/bgi_client.erl\"],
    [{ok, _} = compile:file(S, [{outdir, \"$OUT\"}, return_errors, report]) || S <- Srcs],
    halt()."
ERL=(erl -noshell -pa _build/default/lib/*/ebin -pa "$OUT")

PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; }
trap cleanup EXIT

free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
wait_port() { for _ in $(seq 1 100); do (exec 3<>/dev/tcp/127.0.0.1/"$1") 2>/dev/null && return 0; sleep 0.1; done; return 1; }

go_bins() {
  [ -x "$BIN/server" ] && [ -x "$BIN/client" ] && return 0
  mkdir -p "$BIN"
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e CGO_ENABLED=0 -e GOBIN=/out -v "$BIN":/out "$GO_IMAGE" \
    go install "google.golang.org/grpc/interop/server@$GRPC_GO_VERSION" "google.golang.org/grpc/interop/client@$GRPC_GO_VERSION"
}

FAILED=0
report() { echo "== $1"; }

for mode in $MODES; do
  case "$mode" in
    build) ;;
    self)
      report "本仓 client → 本仓 server"
      PORT=$(free_port)
      "${ERL[@]}" -s bgi_server main -extra --port="$PORT" >/dev/null & PIDS+=($!)
      wait_port "$PORT"
      "${ERL[@]}" -s bgi_client main -extra --server_port="$PORT" --test_case=all || FAILED=1
      ;;
    go-client)
      report "grpc-go $GRPC_GO_VERSION client → 本仓 server"
      go_bins
      PORT=$(free_port)
      "${ERL[@]}" -s bgi_server main -extra --port="$PORT" >/dev/null & PIDS+=($!)
      wait_port "$PORT"
      for c in $CASES; do
        if out=$("$BIN/client" --server_host=localhost --server_port="$PORT" --use_tls=false --test_case="$c" 2>&1); then
          printf '%-30s PASS\n' "$c"
        elif grep -q "Unsupported test case" <<<"$out"; then
          printf '%-30s SKIP (grpc-go client 没有这个用例)\n' "$c"
        else
          printf '%-30s FAIL\n' "$c"; echo "$out" | tail -5 | sed 's/^/    /'; FAILED=1
        fi
      done
      ;;
    go-server)
      report "本仓 client → grpc-go $GRPC_GO_VERSION server"
      go_bins
      PORT=$(free_port)
      "$BIN/server" --port="$PORT" --use_tls=false >/dev/null 2>&1 & PIDS+=($!)
      wait_port "$PORT"
      # grpc-go 的 interop server 没注册 gzip 解压（回 unimplemented "Decompressor is not installed"），
      # 也不检查 expect_compressed：客户端压缩的两个用例对它验证不了
      for c in $CASES; do
        case "$c" in
          client_compressed_unary|client_compressed_streaming)
            printf '%-30s SKIP (grpc-go server 不收 gzip 请求)\n' "$c" ;;
          *) "${ERL[@]}" -s bgi_client main -extra --server_port="$PORT" --test_case="$c" || FAILED=1 ;;
        esac
      done
      ;;
    *) echo "unknown mode $mode"; exit 2 ;;
  esac
done
exit $FAILED
