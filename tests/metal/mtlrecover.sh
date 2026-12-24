#!/bin/bash
# GPU fault isolation and recovery on the guest (needs /tmp/mtlfault built from tests/metal/mtlfault.m):
# 1. a correct process passes; 2. an MMU-faulting process gets an error quickly; 3. the very next
# process passes; 4. a kernel that never ends is killed by the context-switch timeout once a second
# process needs the GPU, and that second process passes; 5. a final process passes.
set -uo pipefail
M=${1:-/tmp/mtlfault}
tmp=$(mktemp -d) || exit 1
hang=
trap 'if [[ -n "$hang" ]]; then kill "$hang" 2>/dev/null || :; fi; rm -rf "$tmp"' EXIT
ok=0
record() {
    printf '%s\n' "$out"
    r=$(printf '%s\n' "$out" | grep -E '^RESULT' | tail -1)
    printf 'RECOVERY %s exit=%s verdict=%s\n' "$1" "$rc" "$r"
    if [[ "$rc" = 0 && "$r" = "RESULT PASS" ]] && ! printf '%s\n' "$out" | grep -qE '^RESULT (FAIL|SKIP)'; then
        ok=$((ok + 1))
    fi
}
step() {
    label=$1; shift
    out=$("$@" 2>&1); rc=$?
    record "$label"
}
step healthy-before "$M" check
step mmu-fault "$M" fault
step healthy-after-fault "$M" check
"$M" hang > "$tmp/hang.txt" 2>&1 &
hang=$!
sleep 3
step healthy-during-spin "$M" check
wait "$hang"; rc=$?
hang=
out=$(cat "$tmp/hang.txt")
record spin-timeout
step healthy-after-spin "$M" check
echo "passed $ok/6"
if [[ "$ok" = 6 ]]; then echo "RESULT PASS"; else echo "RESULT FAIL"; exit 1; fi
