#!/usr/bin/env bash
# health / reflection 与 grpcurl 互通（M11-02）：起一个带 health + reflection 的 server，用 docker 里的
# grpcurl 做 list、describe、按反射编码的 JSON 调用、health Check。需要 docker。
#   scripts/check-grpcurl.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${GRPCURL_IMAGE:-fullstorydev/grpcurl:v1.9.3}"
cd "$ROOT"
rebar3 compile >/dev/null

TMP="$(mktemp -d "${TMPDIR:-/tmp}/bg-grpcurl.XXXXXX")"
ERL_PID=""
cleanup() { [ -n "$ERL_PID" ] && kill "$ERL_PID" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

cat > "$TMP/demo.proto" <<'PROTO'
syntax = "proto3";
package demo;
import "google/protobuf/timestamp.proto";
message HelloRequest { string name = 1; }
message HelloReply { string message = 1; google.protobuf.Timestamp at = 2; }
service Greeter { rpc SayHello(HelloRequest) returns (HelloReply); }
PROTO
cat > "$TMP/demo_impl.erl" <<'IMPL'
-module(demo_impl).
-export([say_hello/2]).
say_hello(#{name := N}, Ctx) -> {ok, #{message => <<"hello ", N/binary>>, at => #{seconds => 1}}, Ctx}.
IMPL

erl -noshell -pa _build/default/lib/*/ebin -eval "
    {ok, _} = application:ensure_all_started(beamai_grpc_server),
    {ok, [#{erl := Erl}]} = beamai_protoc:compile_file(\"$TMP/demo.proto\", [{out_erl, \"$TMP\"}]),
    [{ok, _} = compile:file(F, [{outdir, \"$TMP\"}]) || F <- [Erl, \"$TMP/demo_impl.erl\"]],
    true = code:add_patha(\"$TMP\"),
    {ok, _} = beamai_grpc_server:start(demo, #{port => 0, health => true, reflection => true,
        services => #{<<\"demo.Greeter\">> => #{module => demo_impl, pb => demo_pb}}}),
    ok = file:write_file(\"$TMP/port\", integer_to_list(beamai_grpc_server:port(demo))),
    receive stop -> ok end." &
ERL_PID=$!
for _ in $(seq 1 100); do [ -s "$TMP/port" ] && break; sleep 0.1; done
[ -s "$TMP/port" ] || { echo "FAIL: server 没起来"; exit 1; }
ADDR="127.0.0.1:$(cat "$TMP/port")"

g() { docker run --rm --network host "$IMAGE" -plaintext "$@"; }
expect() {  # expect <描述> <要包含的文本> <输出>
  grep -qF -- "$2" <<<"$3" || { echo "$3"; echo "FAIL: $1（缺 $2）"; exit 1; }
}

out=$(g "$ADDR" list)
for s in demo.Greeter grpc.health.v1.Health grpc.reflection.v1.ServerReflection \
         grpc.reflection.v1alpha.ServerReflection; do
  expect "list" "$s" "$out"
done
out=$(g "$ADDR" describe demo.Greeter)
expect "describe service" "rpc SayHello ( .demo.HelloRequest ) returns ( .demo.HelloReply );" "$out"
out=$(g "$ADDR" describe demo.HelloReply)
expect "describe message（依赖 timestamp.proto）" ".google.protobuf.Timestamp at = 2;" "$out"
out=$(g -d '{"name":"grpcurl"}' "$ADDR" demo.Greeter/SayHello)
expect "按反射调用" '"message": "hello grpcurl"' "$out"
expect "按反射调用（WKT JSON）" '"at": "1970-01-01T00:00:01Z"' "$out"
out=$(g -d '{"service":"demo.Greeter"}' "$ADDR" grpc.health.v1.Health/Check)
expect "health Check" '"status": "SERVING"' "$out"
out=$(g -d '{"service":"no.Such"}' "$ADDR" grpc.health.v1.Health/Check 2>&1 || true)
expect "health Check 未知服务" "NotFound" "$out"
echo "grpcurl: OK"
