#!/bin/bash
# windows_verify.sh — Hermes-side acceptance sweep for a Windows host with Hermes monitor access.
# Reads only. Run from the Hermes host after 10-deploy-monitor.ps1 + 20-verify.ps1 succeeded.
# Exit 0 = all pass; nonzero = failures. Companion: docs/windows-openssh.md.
set -u

HOST="${HOST:-windows.lan}"
EXPECT_HOST="${EXPECT_HOST:-$HOST}"
USERNAME="${USERNAME:-hermes}"
KEY="${KEY:-$HOME/.ssh/hermes-windows}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes -i "$KEY")
FAIL=0
PASS=0

ok()   { PASS=$((PASS+1)); printf 'PASS  %-28s %s\n' "$1" "${2:-}"; }
bad()  { FAIL=$((FAIL+1)); printf 'FAIL  %-28s %s\n' "$1" "${2:-}"; }

run() { # run <command> ; sets OUT and RC
  OUT=$(ssh "${SSH_OPTS[@]}" "${USERNAME}@${HOST}" "$1" 2>&1); RC=$?
}

echo "== windows acceptance sweep =="
echo

# 1. Identity: must land as the confined account, not another local account/administrator
run 'identity'
if [ $RC -eq 0 ] && grep -qi 'hermes' <<<"$OUT" && grep -qi "${EXPECT_HOST%%.*}" <<<"$OUT"; then
  ok 'identity' "$(head -1 <<<"$OUT")"
else
  bad 'identity' "rc=$RC out=$(head -2 <<<"$OUT" | tr '\n' ' ')"
fi

# 2. sysinfo must be Windows 11
run 'sysinfo'
if [ $RC -eq 0 ] && grep -qi 'Windows 11' <<<"$OUT"; then
  ok 'sysinfo' "$(grep -m1 '^OS' <<<"$OUT" | cut -c1-70)"
else
  bad 'sysinfo' "rc=$RC"
fi

# 3. Individual read-only commands
for cmd in 'uptime' 'disk' 'volumes' 'services' 'processes' 'net' 'net-listen' 'hotfix' 'tasks' 'firewall'; do
  run "$cmd"
  if [ $RC -eq 0 ] && [ -n "$OUT" ]; then ok "$cmd" "$(wc -l <<<"$OUT") lines"; else bad "$cmd" "rc=$RC"; fi
done

# 4. Event log (needs Event Log Readers membership)
run 'eventlog system 5'
if [ $RC -eq 0 ] && [ -n "$OUT" ]; then ok 'eventlog system 5' "$(wc -l <<<"$OUT") lines"; else bad 'eventlog system 5' "rc=$RC"; fi
run 'eventlog security 3'
if [ $RC -eq 0 ] && [ -n "$OUT" ]; then ok 'eventlog security 3' "$(wc -l <<<"$OUT") lines"; else bad 'eventlog security 3' "rc=$RC"; fi

# 4b. Time-bounded queries (no 1,000-event cap)
run 'events system 48'
if [ $RC -eq 0 ] && grep -q 'Total' <<<"$OUT"; then ok 'events system 48' "$(grep -m1 'Total' <<<"$OUT" | sed 's/  */ /g')"; else bad 'events system 48' "rc=$RC"; fi
run 'errors system 48'
if [ $RC -eq 0 ] && grep -q '^Log=system' <<<"$OUT"; then ok 'errors system 48' "$(head -1 <<<"$OUT")"; else bad 'errors system 48' "rc=$RC"; fi

# 5. Perf counters (3 samples, ~4 s)
run 'perf'
if [ $RC -eq 0 ] && grep -qi 'processor' <<<"$OUT"; then ok 'perf' "$(grep -c '=' <<<"$OUT") samples"; else bad 'perf' "rc=$RC"; fi

# 6. Negative control: unknown command must be denied with exit 3
run 'whoami /all'
if [ $RC -eq 3 ] && grep -qi 'DENIED' <<<"$OUT"; then ok 'deny unknown command' 'exit 3'; else bad 'deny unknown command' "rc=$RC out=$(head -1 <<<"$OUT")"; fi

# 7. Interactive login: banner only, immediate exit (no shell)
OUT=$(timeout 10 ssh "${SSH_OPTS[@]}" "${USERNAME}@${HOST}" 2>&1); RC=$?
if [ $RC -eq 0 ] && grep -qi 'Hermes monitor shell' <<<"$OUT"; then ok 'interactive: banner only' ''; else bad 'interactive: banner only' "rc=$RC"; fi

# 8. SFTP must be unavailable (no subsystem in managed config)
OUT=$(timeout 10 sftp -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes \
      -i "$KEY" "${USERNAME}@${HOST}" </dev/null 2>&1); RC=$?
if [ $RC -ne 0 ] && ! grep -qi 'sftp>' <<<"$OUT"; then ok 'sftp blocked' ''; else bad 'sftp blocked' "rc=$RC"; fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ] || exit 1
