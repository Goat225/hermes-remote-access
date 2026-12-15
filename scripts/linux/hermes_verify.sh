#!/usr/bin/env bash
# shellcheck disable=SC2016
# (single-quoted strings containing $ are deliberate: verify commands must
#  expand INSIDE the container, not in this script)
# =============================================================================
# hermes_verify.sh — READ-ONLY health check of the Hermes sandbox.
#
# Usage (on the server):
#   sudo bash hermes_verify.sh          # exit 0 = all checks pass, 1 = failures
#
# This script changes NOTHING (its only side effect is recreating /run/sshd
# if missing — the same thing sshd.service does). It is safe to run any time,
# repeatedly, and from cron. It cannot uninstall anything.
# To UNINSTALL, use hermes_rollback.sh — a different, destructive script.
#
# Constants come from /etc/hermes-access.env (written at deploy time), so this
# script can never drift from what was actually deployed. Built-in defaults
# only cover pre-manifest deployments.
#
# Verify tests the REAL boundary, not just the container: the wrapper runs via
# runuser as the hermes account, exercising sshd->ForceCommand->sudoers->docker
# without needing a second host.
# =============================================================================
set -uo pipefail

[[ $EUID -eq 0 ]] || { echo "ABORT: run as root"; exit 2; }
# cron runs this script with PATH=/usr/bin:/bin, which lacks /usr/sbin
# (visudo, sshd, runuser) - append the sbin dirs so scheduled runs behave
# exactly like interactive ones. Harmless when PATH is already complete.
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
# sshd -t/-T read root-owned host keys: when not already root, run via sudo.
SSH="sshd"
if [[ $EUID -ne 0 ]] && command -v sudo >/dev/null && sudo -n true 2>/dev/null; then
  SSH="sudo -n sshd"
fi
# sshd needs its privsep dir at validation time; missing on socket-activated
# hosts until first use. Same guard as setup (mirrors Debian's ssh.service).
mkdir -p /run/sshd

MANIFEST="${MANIFEST:-/etc/hermes-access.env}"
WS="${WS:-hermes-ws}"
HERMES_UID="${HERMES_UID:-3720}"
HERMES_GID="${HERMES_GID:-3720}"
HERMES_ACCESS_HOME="${HERMES_ACCESS_HOME:-/srv/hermes}"
WRAPPER="${WRAPPER:-/usr/local/bin/hermes-shell}"
SUDOERS_FILE="${SUDOERS_FILE:-/etc/sudoers.d/hermes}"
SSHD_DROPIN="${SSHD_DROPIN:-/etc/ssh/sshd_config.d/hermes.conf}"
SSHD_MAIN="${SSHD_MAIN:-/etc/ssh/sshd_config}"
ACT_TIER="${ACT_TIER:-0}"
CONTAINER_MEMORY="${CONTAINER_MEMORY:-256m}"
CONTAINER_PIDS="${CONTAINER_PIDS:-64}"
DIAG_ALLOW="${DIAG_ALLOW:-}"
RO_DIRS="${RO_DIRS:-}"
DEPLOYED_AT="${DEPLOYED_AT:-}"
if [[ -f "$MANIFEST" ]]; then
  unset HERMES_HOME  # legacy manifests stored the account home under HERMES_HOME
  # shellcheck source=/etc/hermes-access.env disable=SC1091
  . "$MANIFEST"
  # Pre-rename manifest compatibility (only set if the manifest defined it).
  if [[ -n "${HERMES_HOME:-}" ]]; then HERMES_ACCESS_HOME="$HERMES_HOME"; fi
else
  echo "NOTE: $MANIFEST missing - using built-in defaults (old deployment?)"
fi
# RO_DIRS is pipe-separated (paths may contain spaces); parse to an array once.
IFS='|' read -ra _rodirs <<< "${RO_DIRS:-}"

FAILS=0
ok()  { echo "  PASS: $*"; }
bad() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
expect_ok()   { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
expect_deny() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$d - unexpectedly ALLOWED"; else ok "$d denied"; fi; }
expect_eq()   { # desc want got
  local d="$1" want="$2" got="$3"
  if [[ "$got" == "$want" ]]; then ok "$d"; else bad "$d: got '${got:-<empty>}', want '$want'"; fi
}

# =============================================================================
# verify
# =============================================================================
echo "== Deploy manifest =="
if [[ -f "$MANIFEST" ]]; then
  ok "manifest present (deployed ${DEPLOYED_AT:-unknown})"
else
  bad "manifest missing - deployed with an older script version"
fi
echo "  WS=$WS UID=$HERMES_UID GID=$HERMES_GID HOME=$HERMES_ACCESS_HOME ACT_TIER=$ACT_TIER"

echo ""
echo "== Container hardening (as configured at deploy time) =="
insp() { docker inspect -f "$1" "$WS" 2>/dev/null; }
expect_eq "rootfs read-only" "true" "$(insp '{{.HostConfig.ReadonlyRootfs}}')"
expect_eq "network none" "none" "$(insp '{{.HostConfig.NetworkMode}}')"
expect_eq "all capabilities dropped" '["ALL"]' "$(insp '{{json .HostConfig.CapDrop}}')"
if insp '{{json .HostConfig.SecurityOpt}}' | grep -q no-new-privileges; then ok "no-new-privileges"; else bad "no-new-privileges missing"; fi
expect_eq "pids-limit $CONTAINER_PIDS" "$CONTAINER_PIDS" "$(insp '{{.HostConfig.PidsLimit}}')"
_mem_to_bytes() { case "$1" in *m) echo $(( ${1%m} * 1048576 )) ;; *g) echo $(( ${1%g} * 1073741824 )) ;; *) echo "$1" ;; esac; }
expect_eq "memory $CONTAINER_MEMORY" "$( _mem_to_bytes "$CONTAINER_MEMORY" )" "$(insp '{{.HostConfig.Memory}}')"
expect_eq "restart unless-stopped" "unless-stopped" "$(insp '{{.HostConfig.RestartPolicy.Name}}')"
if insp '{{json .HostConfig.Binds}}' | grep -q '/var/log:/var/log:ro'; then ok "/var/log mounted ro"; else bad "/var/log bind not ro"; fi
if insp '{{json .HostConfig.Binds}}' | grep -q ':/workspace:rw'; then ok "/workspace scratch rw"; else bad "/workspace bind missing"; fi
for d in "${_rodirs[@]}"; do
  _rb="$(basename "$d")"
  if insp '{{json .HostConfig.Binds}}' | grep -q ":/rologs/$_rb:ro"; then
    ok "rologs bind :ro - $_rb ($d)"
  else
    bad "rologs bind missing or writable: $_rb ($d)"
  fi
done

echo ""
echo "== In-container, as uid $HERMES_UID (the real principal) =="
expect_ok   "scratch write in /workspace" docker exec --user "$HERMES_UID" "$WS" sh -c 'touch /workspace/.verify && rm -f /workspace/.verify'
expect_ok   "read /proc (host-wide stats: meminfo/loadavg are not cgroup-virtualized)" docker exec --user "$HERMES_UID" "$WS" sh -c 'cat /proc/loadavg'
expect_ok   "HOME writable" docker exec --user "$HERMES_UID" "$WS" sh -c 'test -w "$HOME"'
expect_deny "write /etc (ro rootfs)" docker exec --user "$HERMES_UID" "$WS" sh -c 'touch /etc/verify-deny'
expect_deny "write /var/log (ro mount)" docker exec --user "$HERMES_UID" "$WS" sh -c 'touch /var/log/verify-deny'
expect_deny "docker socket reachable" docker exec --user "$HERMES_UID" "$WS" sh -c 'test -e /var/run/docker.sock'

echo ""
echo "== RO_DIRS readable + read-only in the jail =="
if (( ${#_rodirs[@]} )); then
  for d in "${_rodirs[@]}"; do
    _rb="$(basename "$d")"
    expect_ok   "list /rologs/$_rb" docker exec --user "$HERMES_UID" "$WS" sh -c "ls '/rologs/$_rb' >/dev/null"
    _rf="$(docker exec --user "$HERMES_UID" "$WS" sh -c "find '/rologs/$_rb' -type f 2>/dev/null | head -1" 2>/dev/null || true)"
    if [[ -n "${_rf:-}" ]]; then
      expect_ok "read a file in /rologs/$_rb" docker exec --user "$HERMES_UID" "$WS" sh -c "head -c1 '$_rf' >/dev/null"
    else
      echo "  WARN: no files found under /rologs/$_rb - read check skipped"
    fi
    expect_deny "write /rologs/$_rb (ro mount)" docker exec --user "$HERMES_UID" "$WS" sh -c "touch '/rologs/$_rb/.verify-deny'"
  done
else
  echo "  (no RO_DIRS deployed)"
fi

echo ""
echo "== Log readability (depends on group-add at deploy; honest per-host check) =="
LOGOK=0
for f in /var/log/syslog /var/log/auth.log /var/log/dpkg.log; do
  if docker exec --user "$HERMES_UID" "$WS" sh -c "head -c1 $f" >/dev/null 2>&1; then
    ok "reads $f"; LOGOK=1
  fi
done
if docker exec --user "$HERMES_UID" "$WS" sh -c 'ls /var/log/journal >/dev/null 2>&1'; then
  ok "reads journald store"; LOGOK=1
fi
if [[ $LOGOK -eq 0 ]]; then
  echo "  WARN: no system logs readable as uid $HERMES_UID - container likely predates the group-add fix; re-run hermes_access_setup.sh"
fi

echo ""
echo "== Real entrypoint path (wrapper -> sudoers -> docker, as the hermes account) =="
if id hermes >/dev/null 2>&1; then
  OUT="$(runuser -u hermes -- env SSH_ORIGINAL_COMMAND='id -u' "$WRAPPER" 2>/dev/null)"
  if [[ "$OUT" == "$HERMES_UID" ]]; then
    ok "wrapper executes jailed, as uid $HERMES_UID"
  else
    bad "wrapper check: got '${OUT:-<empty>}' (sudoers or container broken?)"
  fi
  expect_deny "unlisted 'docker restart' (falls to jailed branch)" runuser -u hermes -- env SSH_ORIGINAL_COMMAND='docker restart hermes-nonallowed-verify' "$WRAPPER"
  if [[ -n "${DIAG_ALLOW:-}" ]]; then
    IFS='|' read -ra _dv <<< "$DIAG_ALLOW"
    expect_ok   "DIAG exact-argv runs on host: ${_dv[0]}" runuser -u hermes -- env SSH_ORIGINAL_COMMAND="${_dv[0]}" "$WRAPPER"
    expect_deny "DIAG mutated argv falls to jailed branch" runuser -u hermes -- env SSH_ORIGINAL_COMMAND="x-mutated ${_dv[0]}" "$WRAPPER"
  fi
  echo "  sudoers allowlist for hermes:"
  sudo -l -U hermes 2>/dev/null | sed 's/^/    /' || bad "cannot read sudoers allowlist"
else
  bad "hermes account missing"
fi

echo ""
echo "== Config sanity =="
if visudo -cf "$SUDOERS_FILE" >/dev/null 2>&1; then ok "sudoers.d/hermes valid"; else bad "sudoers.d/hermes INVALID or missing"; fi
if $SSH -t -f "$SSHD_MAIN" 2>/dev/null; then ok "sshd config valid"; else bad "sshd config INVALID"; fi
# capture-then-grep (never `sshd -T | grep -q` under pipefail - SIGPIPE, rc 141)
mkdir -p /run/sshd   # re-ensure: systemd may drop the RuntimeDirectory mid-run
FC_OUT="$($SSH -T -f "$SSHD_MAIN" -C user=hermes,host=localhost,addr=127.0.0.1 2>/dev/null || true)"
if grep -q "^forcecommand $WRAPPER" <<<"$FC_OUT"; then
  ok "ForceCommand active for hermes"
else
  bad "ForceCommand missing for hermes"
fi
SFTP_OUT="$($SSH -T -f "$SSHD_MAIN" -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null || true)"
if grep -q '^subsystem sftp' <<<"$SFTP_OUT"; then
  ok "global sshd config intact (sftp still works for other users)"
else
  bad "hermes Match block leaks into global sshd config"
fi
if grep -q '^Match all' "$SSHD_DROPIN" 2>/dev/null; then
  ok "drop-in terminated with 'Match all'"
else
  bad "drop-in missing 'Match all' terminator"
fi
if grep -q "command=\"$WRAPPER\"" "$HERMES_ACCESS_HOME/.ssh/authorized_keys" 2>/dev/null; then
  ok "authorized_keys carries command= backstop"
else
  bad "authorized_keys missing command= backstop"
fi

echo ""
echo "== Real SSH path (run from a DIFFERENT host with the hermes key) =="
cat <<'EOF'
  ssh -i ~/.ssh/hermes-<box> hermes@<host> 'echo hi && cat /proc/loadavg'   # must print host load
  ssh -i ~/.ssh/hermes-<box> hermes@<host> 'touch /etc/nope'               # must FAIL: Read-only file system
  ssh -i ~/.ssh/hermes-<box> hermes@<host> 'ls /var/run/docker.sock'        # must FAIL: No such file
  ssh -i ~/.ssh/hermes-<box> hermes@<host> 'docker restart <allowed>'     # ACT only; must be EXACT argv
  # expected on deny: "docker: not found" (jailed branch) or "Read-only file
  # system" - NOT a connection error. A connection error means the sandbox
  # itself is down (fail-closed), which you should investigate.
EOF

echo ""
if [[ $FAILS -eq 0 ]]; then
  echo "ALL CHECKS PASSED (read-only check; nothing was modified)"
  exit 0
else
  echo "$FAILS CHECK(S) FAILED"
  exit 1
fi
