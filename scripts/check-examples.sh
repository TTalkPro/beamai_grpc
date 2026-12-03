#!/usr/bin/env bash
# 示例工程验收（M6-06）：从干净状态编译、无改动再编不重新生成、改被 import 的 .proto 触发重编、
# clean 只删生成物。CI 里跑这个脚本。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/examples/helloworld"

rm -rf _build src/pb include rebar.lock
out=$(rebar3 compile 2>&1) || { echo "$out"; exit 1; }
grep -q "Compiled 2 .proto" <<<"$out" || { echo "$out"; echo "FAIL: 没有生成"; exit 1; }
for f in src/pb/helloworld_pb.erl src/pb/common_pb.erl src/pb/helloworld_greeter_bhvr.erl \
         src/pb/helloworld_greeter_client.erl include/helloworld_pb.hrl; do
  [ -f "$f" ] || { echo "FAIL: 缺 $f"; exit 1; }
done

out=$(rebar3 compile 2>&1)
if grep -q "Compiled .* .proto" <<<"$out"; then echo "FAIL: 没改动也重新生成"; exit 1; fi

backup="$(mktemp)"
cp proto/common.proto "$backup"
trap 'mv "$backup" proto/common.proto' EXIT
printf '\nmessage Extra { int32 n = 1; }\n' >> proto/common.proto
out=$(rebar3 compile 2>&1)
grep -q "Compiled 2 .proto" <<<"$out" || { echo "$out"; echo "FAIL: 改了被 import 的文件没重编"; exit 1; }

erl -noshell -pa _build/default/lib/*/ebin -pa _build/default/checkouts/*/ebin \
  -eval '#{json := <<"{\"mood\":\"HAPPY\",\"name\":\"world\"}">>} = helloworld:demo(), halt().'

rebar3 clean >/dev/null
if [ -e src/pb ] || [ -e include ]; then echo "FAIL: clean 后还有生成物"; exit 1; fi
[ -f proto/helloworld.proto ] && [ -f src/hw_greeter.erl ] || { echo "FAIL: clean 删了源文件"; exit 1; }
rm -rf _build rebar.lock
echo "examples/helloworld: OK"
