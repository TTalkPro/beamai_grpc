#!/usr/bin/env bash
# Regenerate golden expect lines for negative cases.
# Usage: gen.sh [case-file...]   (default: all cases/*.case next to this script)
# For each case: split "//--- name" sections into a fresh temp dir, compile the
# first file with protoc, and rewrite the "// expect:" / "// expect-exit:" header
# lines from the actual stderr + exit code.  Other header lines are kept.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PROTOC=${PROTOC:-$HOME/.cache/beamai_grpc-refs/bin/protoc}
PBSRC=${PBSRC:-$HOME/.cache/beamai_grpc-refs/protobuf/src}
WORKROOT=$HERE/work
mkdir -p "$WORKROOT"
[ $# -eq 0 ] && set -- "$HERE"/cases/*.case
for c in "$@"; do
  tmp=$(mktemp -d "$WORKROOT/case.XXXXXX")
  awk -v dir="$tmp" '
    /^\/\/--- / { f = dir "/" substr($0, 7); d = f; sub(/\/[^\/]*$/, "", d); system("mkdir -p \"" d "\""); n++; if (n == 1) print substr($0, 7) > (dir "/.main"); printf "" > f; next }
    n > 0 { print >> f }
  ' "$c"
  main=$(cat "$tmp/.main"); rm -f "$tmp/.main"
  incs=(-I"$tmp")
  if grep -rqs 'google/protobuf/' "$tmp"; then incs+=(-I"$PBSRC"); fi
  # dirs for nested deps (e.g. sub/dep.proto) need to exist
  err=$(cd "$tmp" && "$PROTOC" "${incs[@]}" --descriptor_set_out=/dev/null "$main" 2>&1 >/dev/null)
  rc=$?
  err=${err//"$tmp/"/}
  err=${err//"$PBSRC/"/}
  {
    awk '/^\/\/--- /{exit} {print}' "$c" | grep -vE '^// (expect|expect-exit):'
    if [ -n "$err" ]; then printf '%s\n' "$err" | sed 's|^|// expect: |'; fi
    echo "// expect-exit: $rc"
    sed -n '/^\/\/--- /,$p' "$c"
  } > "$c.new"
  mv "$c.new" "$c"
  rm -rf "$tmp"
  printf '%-60s exit=%s\n' "$(basename "$c")" "$rc"
done
