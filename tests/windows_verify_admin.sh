#!/bin/bash
# windows_verify_admin.sh — FULL ADMIN tier acceptance sweep for a Windows host.
# Post-admin there is no ForceCommand wrapper, so commands run through the
# normal shell (cmd.exe). Proves the elevated token with operations a
# standard user cannot do: protected-path write, HKLM write, WMI, SCM,
# Administrators membership, high integrity level.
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

echo "== windows ADMIN sweep =="
echo

# 1. Identity + elevated token
run 'whoami'
if [ $RC -eq 0 ] && grep -qi "${EXPECT_HOST%%.*}" <<<"$OUT" && grep -qi 'hermes' <<<"$OUT"; then ok 'whoami' "$(tr -d '\r' <<<"$OUT")"; else bad 'whoami' "rc=$RC"; fi
run 'whoami /groups'
if grep -qi 'BUILTIN\\Administrators' <<<"$OUT" && grep -qi 'High Mandatory Level' <<<"$OUT"; then
    ok 'admin token' 'Administrators + High Mandatory Level'
else
    bad 'admin token' 'missing Administrators or High integrity'
fi
run 'net localgroup Administrators'
if [ $RC -eq 0 ] && grep -qi 'hermes' <<<"$OUT"; then ok 'local Administrators' 'hermes listed'; else bad 'local Administrators' "rc=$RC"; fi

# 2. Protected-path write (standard users cannot)
run 'echo hermes-admin-ok> "C:\Program Files\hermes-admin-probe.txt"'
if [ $RC -eq 0 ]; then ok 'write C:\Program Files' 'created probe file'; else bad 'write C:\Program Files' "rc=$RC"; fi
run 'type "C:\Program Files\hermes-admin-probe.txt"'
if grep -q 'hermes-admin-ok' <<<"$OUT"; then ok 'read back probe' 'content match'; else bad 'read back probe' "rc=$RC"; fi
run 'del "C:\Program Files\hermes-admin-probe.txt"'
if [ $RC -eq 0 ]; then ok 'delete probe' 'cleaned up'; else bad 'delete probe' "rc=$RC"; fi

# 3. HKLM write
run 'reg add "HKLM\SOFTWARE\HermesAdminProbe" /v ok /t REG_SZ /d 1 /f'
if [ $RC -eq 0 ]; then ok 'HKLM write' 'reg add ok'; else bad 'HKLM write' "rc=$RC"; fi
run 'reg query "HKLM\SOFTWARE\HermesAdminProbe" /v ok'
if [ $RC -eq 0 ] && grep -q 'HermesAdminProbe' <<<"$OUT"; then ok 'HKLM read back' 'value present'; else bad 'HKLM read back' "rc=$RC"; fi
run 'reg delete "HKLM\SOFTWARE\HermesAdminProbe" /f'
if [ $RC -eq 0 ]; then ok 'HKLM cleanup' 'deleted'; else bad 'HKLM cleanup' "rc=$RC"; fi

# 4. SCM + WMI (denied to network-logon standard users on this host)
run 'sc query Spooler'
if [ $RC -eq 0 ] && grep -qi 'RUNNING' <<<"$OUT"; then ok 'SCM query' 'Spooler RUNNING'; else bad 'SCM query' "rc=$RC"; fi
run 'powershell -NoProfile -Command "(Get-CimInstance Win32_OperatingSystem).Caption"'
if [ $RC -eq 0 ] && grep -qi 'Windows' <<<"$OUT"; then ok 'WMI' "$(tr -d '\r' <<<"$OUT" | tail -1)"; else bad 'WMI' "rc=$RC"; fi

# 5. ForceCommand really gone: the wrapper verb `identity` must NOT work
run 'identity'
if [ $RC -ne 0 ] && ! grep -q 'User   :' <<<"$OUT"; then ok 'no ForceCommand' 'wrapper bypassed'; else bad 'no ForceCommand' 'wrapper still active'; fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ] || exit 1
