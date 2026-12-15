#!/bin/bash
# windows_verify_act.sh — ACT-tier acceptance sweep for a Windows host.
# Runs the MONITOR sweep first, then exercises the ACT grants:
#   * allowlisted service restart (Spooler)
#   * bounded config write/read/list
#   * negative controls (non-allowlisted service, path-traversal key)
# Exit 0 = all pass; nonzero = failures.
set -u

HOST="${HOST:-windows.lan}"
EXPECT_HOST="${EXPECT_HOST:-$HOST}"
USERNAME="${USERNAME:-hermes}"
KEY="${KEY:-$HOME/.ssh/hermes-windows}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes -i "$KEY")
FAIL=0
PASS=0

ok()  { PASS=$((PASS+1)); printf 'PASS  %-30s %s\n' "$1" "${2:-}"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL  %-30s %s\n' "$1" "${2:-}"; }
run() { OUT=$(ssh "${SSH_OPTS[@]}" "${USERNAME}@${HOST}" "$1" 2>&1); RC=$?; }

echo "== windows ACT sweep =="
echo

# 0. MONITOR tier still green
if bash "$(dirname "$0")/windows_verify.sh" >/tmp/windows_monitor_sweep.out 2>&1; then
    ok 'MONITOR sweep' "$(tail -1 /tmp/windows_monitor_sweep.out)"
else
    bad 'MONITOR sweep' "$(tail -1 /tmp/windows_monitor_sweep.out)"
fi
echo

# 1. Grant inventory
run 'act list'
if [ $RC -eq 0 ] && grep -q 'Spooler' <<<"$OUT"; then ok 'act list' "$(head -1 <<<"$OUT")"; else bad 'act list' "rc=$RC"; fi

# 2. Allowlisted service restart
run 'act restart Spooler'
if [ $RC -eq 0 ] && grep -q 'after' <<<"$OUT" && grep -q 'RUNNING' <<<"$OUT"; then
    ok 'act restart Spooler' "$(grep 'after' <<<"$OUT" | tr -s ' ')"
else
    bad 'act restart Spooler' "rc=$RC out=$(tr '\n' ' ' <<<"$OUT" | cut -c1-160)"
fi

# 3. Config write/read/list
run 'act config-write test-key hermes-act-ok'
if [ $RC -eq 0 ]; then ok 'act config-write' "$(head -1 <<<"$OUT")"; else bad 'act config-write' "rc=$RC"; fi
run 'act config-read test-key'
if [ $RC -eq 0 ] && grep -q 'hermes-act-ok' <<<"$OUT"; then ok 'act config-read' 'value round-trip'; else bad 'act config-read' "rc=$RC"; fi
run 'act config-list'
if [ $RC -eq 0 ] && grep -q 'test-key.txt' <<<"$OUT"; then ok 'act config-list' 'test-key.txt present'; else bad 'act config-list' "rc=$RC"; fi

# 4. Negative controls
run 'act restart Dnscache'
if [ $RC -eq 3 ] && grep -qi 'DENIED' <<<"$OUT"; then ok 'deny non-allowlisted service' 'exit 3'; else bad 'deny non-allowlisted service' "rc=$RC"; fi
run 'act config-write ../escape nope'
if [ $RC -eq 3 ] && grep -qi 'DENIED' <<<"$OUT"; then ok 'deny path traversal key' 'exit 3'; else bad 'deny path traversal key' "rc=$RC"; fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ] || exit 1
