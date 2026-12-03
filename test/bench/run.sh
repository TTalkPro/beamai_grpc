#!/usr/bin/env bash
# 基准（M11-05）：ghz 压本仓 server 与 grpcbox server（同一个 grpc.testing.TestService，各自的 interop
# 实现），结果写成 markdown 表格到 stdout。ghz 用 docker 里的 golang 编译，缓存在 $BEAMAI_GRPC_REFS/bench-bin；
# grpcbox 取自 $BEAMAI_GRPC_REFS/grpcbox（复制到 _build/bench 里构建）。
#   test/bench/run.sh [ours|grpcbox ...]      缺省两个都跑
#   DURATION=10s WARMUP=2s ROUNDS=3 test/bench/run.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
REFS="${BEAMAI_GRPC_REFS:-$HOME/.cache/beamai_grpc-refs}"
GHZ_VERSION="${GHZ_VERSION:-v0.120.0}"
GO_IMAGE="${GO_IMAGE:-golang:1.24}"
GHZ="$REFS/bench-bin/ghz"
DURATION="${DURATION:-10s}"
WARMUP="${WARMUP:-2s}"
ROUNDS="${ROUNDS:-3}"
OUT="$ROOT/_build/bench"
SERVERS="${*:-ours grpcbox grpcbox_bigwin}"
PROTO_ROOT="$REFS/grpc-proto"
cd "$ROOT"

[ -x "$GHZ" ] || { mkdir -p "$(dirname "$GHZ")"; docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e CGO_ENABLED=0 \
  -e GOBIN=/out -v "$(dirname "$GHZ")":/out "$GO_IMAGE" go install "github.com/bojand/ghz/cmd/ghz@$GHZ_VERSION" >/dev/null; }

# 本仓：interop 的 bgi_server（test/interop/run.sh 的构建步骤）
test/interop/run.sh build >/dev/null
mkdir -p "$OUT"
erl -noshell -pa _build/default/lib/*/ebin -eval "{ok, _} = compile:file(\"test/bench/bgb_probe.erl\", [{outdir, \"$OUT\"}]), halt()."

# grpcbox
if [[ " $SERVERS " == *" grpcbox "* ]] && [ ! -d "$OUT/grpcbox/_build/interop" ]; then
  rm -rf "$OUT/grpcbox" && cp -r "$REFS/grpcbox" "$OUT/grpcbox" && rm -rf "$OUT/grpcbox/.git"
  (cd "$OUT/grpcbox" && rebar3 as interop compile >/dev/null)
fi

PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; }
trap cleanup EXIT
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
wait_port() { for _ in $(seq 1 100); do (exec 3<>/dev/tcp/127.0.0.1/"$1") 2>/dev/null && return 0; sleep 0.1; done; return 1; }
COOKIE="bgb$$"
NODE_SUFFIX="$$"

start_server() {  # start_server <ours|grpcbox|grpcbox_bigwin> <port>
  case "$1" in
    ours)
      erl -noshell -sname "bgb_srv$NODE_SUFFIX" -setcookie "$COOKIE" -pa _build/default/lib/*/ebin \
          -pa _build/interop -pa "$OUT" -s bgi_server main -extra --port="$2" --compression=none >/dev/null 2>&1 & PIDS+=($!) ;;
    grpcbox|grpcbox_bigwin)
      # grpcbox 的 interop 配置把 initial_window_size 定在 65535（对大消息不公平）；
      # grpcbox_bigwin 是把它调大后的对照
      local win='#{initial_window_size => 65535}'
      [ "$1" = grpcbox_bigwin ] && win="#{initial_window_size => ${GRPCBOX_WINDOW:-1048576}}"
      (cd "$OUT/grpcbox" && exec erl -noshell -sname "bgb_box${1}_$NODE_SUFFIX" -setcookie "$COOKIE" \
          -pa _build/interop/lib/*/ebin -pa _build/interop/extras/interop/src -pa "$OUT" -eval "
            {ok, [Cfg]} = file:consult(\"interop/config/sys.config\"),
            [S] = proplists:get_value(servers, proplists:get_value(grpcbox, Cfg)),
            S1 = case S of
                     #{server_opts := SO} ->
                         S#{server_opts => SO${win}};
                     _ ->
                         S
                 end,
            S2 = S1#{listen_opts => #{port => $2, ip => {127,0,0,1}}},
            application:load(grpcbox),
            application:set_env(grpcbox, servers, [S2]),
            {ok, _} = application:ensure_all_started(grpcbox),
            receive stop -> ok end." >/dev/null 2>&1) & PIDS+=($!) ;;
  esac
  wait_port "$2"
}

zeros() { python3 -c "import base64,sys; print(base64.b64encode(bytes(int(sys.argv[1]))).decode())" "$1"; }
P1K=$(zeros 1024); P256K=$(zeros 262144)
R100=$(python3 -c 'import json; print(json.dumps({"response_parameters":[{"size":1024}]*100}))')
D10=$(python3 -c 'import json; print(json.dumps([{"response_parameters":[{"size":1024}],"payload":{"body":""}}]*10))')

# 名字|方法|数据|并发|连接数|服务端（缺省 ours grpcbox）
SCENARIOS=(
  "unary 空消息|EmptyCall|{}|50|1"
  "unary 空消息，8 连接|EmptyCall|{}|200|8"
  "unary 1 KiB|UnaryCall|{\"response_size\":1024,\"payload\":{\"body\":\"$P1K\"}}|50|4"
  "unary 256 KiB|UnaryCall|{\"response_size\":262144,\"payload\":{\"body\":\"$P256K\"}}|16|4|ours grpcbox grpcbox_bigwin"
  "server streaming 100×1 KiB|StreamingOutputCall|$R100|20|4"
  "bidi 10 来回×1 KiB|FullDuplexCall|$D10|20|4"
)

ghz_run() {  # ghz_run <port> <method> <data> <c> <conns> <duration> -> json
  local data_file="$OUT/ghz-data.json"
  printf '%s' "$3" > "$data_file"
  "$GHZ" --insecure --import-paths "$PROTO_ROOT" --proto "$PROTO_ROOT/grpc/testing/test.proto" \
    --call "grpc.testing.TestService.$2" -D "$data_file" -c "$4" --connections "$5" -z "$6" \
    --duration-stop=wait -O json "127.0.0.1:$1"
}
summary() {
  python3 -c '
import json,sys
r=json.load(sys.stdin)
lat={d["percentage"]:d["latency"]/1e6 for d in (r.get("latencyDistribution") or [])}
errs={k:v for k,v in (r.get("statusCodeDistribution") or {}).items() if k!="OK"}
print("%.0f|%.2f|%.2f|%s" % (r["rps"], lat.get(50,0), lat.get(99,0), " ".join("%s:%d" % kv for kv in sorted(errs.items())) or "0"))'
}

# 本仓 server 上按进程类别统计这段时间的 reductions：连接进程（拆帧 / 组帧 / HTTP/2）与 handler 进程。
# 第二次快照在压测结束前 0.5 s 自己取（结束后 ghz 关了连接，连接进程就看不到了）
probe_start() {  # probe_start <毫秒>
  rm -f "$OUT/probe.out"
  erl -noshell -sname "bgb_probe$NODE_SUFFIX" -setcookie "$COOKIE" -pa "$OUT" -eval "
    [_, H] = string:split(atom_to_list(node()), \"@\"),
    N = list_to_atom(\"bgb_srv$NODE_SUFFIX@\" ++ H),
    B = rpc:call(N, bgb_probe, snapshot, []),
    ok = file:write_file(\"$OUT/probe.ready\", <<>>),
    timer:sleep($1),
    #{conn := C, short := Hd, other := O} = bgb_probe:diff(B, rpc:call(N, bgb_probe, snapshot, [])),
    T = max(1, C + Hd + O),
    ok = file:write_file(\"$OUT/probe.out\", io_lib:format(\"~.1f|~.1f|~.1f\", [100*C/T, 100*Hd/T, 100*O/T])),
    halt()." & PROBE=$!
  for _ in $(seq 1 100); do [ -e "$OUT/probe.ready" ] && break; sleep 0.1; done
  rm -f "$OUT/probe.ready"
}
# 要在主 shell 里 wait（命令替换是子 shell，等不到这个后台进程）
probe_stop() { wait "$PROBE" 2>/dev/null || true; }

echo "机器：$(nproc) 核，开始时 $(uptime | sed 's/.*load average/load average/')；每项 $WARMUP 预热 + $DURATION，$ROUNDS 轮取 rps 中位数"
echo
# 共享机器上负载会变：两个服务端同时起着，每个场景里交替压，跑 ROUNDS 轮，取 rps 中位数那一轮
declare -A PORTS
for srv in $SERVERS; do PORTS[$srv]=$(free_port); start_server "$srv" "${PORTS[$srv]}"; done
ROWS="$OUT/rows.txt"; : > "$ROWS"
for round in $(seq 1 "$ROUNDS"); do
  for sc in "${SCENARIOS[@]}"; do
    IFS='|' read -r name method data c conns sc_servers <<<"$sc"
    [ -z "$sc_servers" ] && sc_servers="ours grpcbox"
    for srv in $sc_servers; do
      PORT=${PORTS[$srv]}
      ghz_run "$PORT" "$method" "$data" "$c" "$conns" "$WARMUP" >/dev/null || true
      [ "$srv" = ours ] && probe_start $(( ${DURATION%s} * 1000 - 500 ))
      line=$(ghz_run "$PORT" "$method" "$data" "$c" "$conns" "$DURATION" | summary)
      share="-|-|-"
      if [ "$srv" = ours ]; then probe_stop; share=$(cat "$OUT/probe.out" 2>/dev/null || echo "-|-|-"); fi
      echo "$srv|$name|$line|$share" >> "$ROWS"
    done
  done
done
echo "结束时 $(uptime | sed 's/.*load average/load average/')"
echo
echo "| 服务端 | 场景 | rps | p50 ms | p99 ms | 非 OK | 连接进程 % | handler % | 其他 % | 各轮 rps |"
echo "|---|---|---:|---:|---:|---:|---:|---:|---:|---|"
python3 - "$ROWS" <<'PY'
import sys
rows = [l.rstrip("\n").split("|") for l in open(sys.argv[1]) if l.strip()]
groups = {}
for r in rows:
    groups.setdefault((r[0], r[1]), []).append(r)
for (srv, name), rs in groups.items():
    srt = sorted(rs, key=lambda r: float(r[2]))
    med = srt[len(srt) // 2]
    print("| " + " | ".join(med) + " | " + " / ".join(r[2] for r in rs) + " |")
PY
