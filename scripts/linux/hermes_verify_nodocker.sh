#!/usr/bin/env bash
# =============================================================================
# hermes_verify_nodocker.sh — read-only health check for the no-Docker access
# package (DietPi / small boards). Exit 0 = all pass, nonzero = failures
# (cron-friendly). Changes nothing about the deployment.
#
# Run as root ON the box:  sudo bash hermes_verify_nodocker.sh
# Sources /etc/hermes-access.env, so it always checks what was actually
# deployed (MODE must be nodocker).
# =============================================================================
set -euo pipefail
MANIFEST="${MANIFEST:-/etc/hermes-access.env}"
[[ $EUID -eq 0 ]] || { echo "ABORT: run as root"; exit 1; }
[[ -f "$MANIFEST" ]] || { echo "FAIL: manifest $MANIFEST missing - nothing deployed?"; exit 1; }
unset HERMES_HOME  # legacy manifests stored the account home under HERMES_HOME
# shellcheck disable=SC1090
source "$MANIFEST"
if [[ -z "${HERMES_ACCESS_HOME:-}" && -n "${HERMES_HOME:-}" ]]; then
  HERMES_ACCESS_HOME="$HERMES_HOME"  # pre-rename manifest compatibility
fi
[[ "${MODE:-}" == "nodocker" ]] || { echo "FAIL: manifest MODE=${MODE:-<unset>} is not nodocker - wrong verify script"; exit 1; }

fails=0
ck() { # ck <label> <command...>  — append to fails on nonzero
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then
    echo "  PASS: $label"
  else
    echo "  FAIL: $label"; fails=$((fails+1))
  fi
}

echo "== files + permissions =="
ck "wrapper present root:root 755" test -x "$WRAPPER"
ck "wrapper owner root"            bash -c "[[ \"\$(stat -c '%U:%G' '$WRAPPER')\" == 'root:root' ]]"
ck "sudoers file present"          test -f "$SUDOERS_FILE"
ck "sudoers perms 440"             bash -c "[[ \"\$(stat -c '%a' '$SUDOERS_FILE')\" == '440' ]]"
ck "sudoers valid (visudo -cf)"    visudo -cf "$SUDOERS_FILE"
ck "sshd drop-in present"          test -f "$SSHD_DROPIN"
ck "jailed PATH dir root:root 755" bash -c "[[ \"\$(stat -c '%U:%G %a' '$BIN_DIR')\" == 'root:root 755' ]]"
ck "authorized_keys present"       test -f "$HERMES_ACCESS_HOME/.ssh/authorized_keys"

echo "== account =="
ck "hermes account exists (uid $HERMES_UID)" bash -c "[[ \"\$(id -u hermes 2>/dev/null)\" == '$HERMES_UID' ]]"
for g in adm systemd-journal; do
  if getent group "$g" >/dev/null 2>&1; then
    ck "hermes in '$g' group" id -nG hermes 2>/dev/null | grep -qw "$g"
  fi
done
ck "account is NOT in sudo group" bash -c "! id -nG hermes 2>/dev/null | grep -qw sudo"
ck "account is NOT in docker group" bash -c "! id -nG hermes 2>/dev/null | grep -qw docker"

echo "== rbash sandbox branch =="
NBINS="$(find "$BIN_DIR" -maxdepth 1 -type l 2>/dev/null | wc -l)"
echo "  jailed PATH binaries: $NBINS"
ck "jailed PATH has binaries"     bash -c "[[ '$NBINS' -gt 0 ]]"
DANGER="$(find "$BIN_DIR" -maxdepth 1 -type l -printf '%f\n' 2>/dev/null | grep -Ex '(find|awk|gawk|mawk|perl|python.*|ruby|php|bash|sh|dash|ssh|scp|tar|cpio|sed|xargs|make|gcc|systemctl|mount|umount|reboot|shutdown|poweroff|halt|sudo|su|apt|apt-get|dpkg|docker|chmod|chown|dd|nc|curl|wget|busybox)' || true)"
if [[ -n "$DANGER" ]]; then
  echo "  FAIL: dangerous binaries linked in jailed PATH: $DANGER"; fails=$((fails+1))
else
  echo "  PASS: no dangerous binaries in jailed PATH"
fi
# honest listing (not an assertion): show what IS linked
find "$BIN_DIR" -maxdepth 1 -type l -printf '  symlink: %f -> %l\n' 2>/dev/null || true

echo "== wrapper behaviour (as hermes, via runuser) =="
if command -v runuser >/dev/null 2>&1; then
  OUT="$(runuser -u hermes -- env SSH_ORIGINAL_COMMAND='id -u' "$WRAPPER" 2>/dev/null)" || OUT=""
  if [[ "$OUT" == "$HERMES_UID" ]]; then
    echo "  PASS: 'id -u' through rbash = $OUT (confined uid, not root)"
  else
    echo "  FAIL: 'id -u' gave '${OUT:-<empty>}' (expected $HERMES_UID)"; fails=$((fails+1))
  fi
  if runuser -u hermes -- env SSH_ORIGINAL_COMMAND='/bin/cat /etc/hostname' "$WRAPPER" >/dev/null 2>&1; then
    echo "  FAIL: rbash accepted a slash-qualified command"; fails=$((fails+1))
  else
    echo "  PASS: slash-qualified command rejected by rbash"
  fi
  if runuser -u hermes -- env SSH_ORIGINAL_COMMAND='cd /tmp' "$WRAPPER" >/dev/null 2>&1; then
    echo "  FAIL: rbash allowed 'cd'"; fails=$((fails+1))
  else
    echo "  PASS: cd rejected by rbash"
  fi
else
  echo "  WARN: runuser unavailable - skipped live wrapper tests"
fi

echo "== sshd effective config (both directions) =="
mkdir -p /run/sshd
SSH_BIN="sshd"
command -v sshd >/dev/null 2>&1 || SSH_BIN="/usr/sbin/sshd"
FC_OUT="$("$SSH_BIN" -T -f "$SSHD_MAIN" -C user=hermes,host=localhost,addr=127.0.0.1 2>/dev/null || true)"
if grep -q "^forcecommand $WRAPPER" <<<"$FC_OUT"; then
  echo "  PASS: ForceCommand -> $WRAPPER for user=hermes"
else
  echo "  FAIL: no ForceCommand for hermes in effective sshd config"; fails=$((fails+1))
fi
SFTP_OUT="$("$SSH_BIN" -T -f "$SSHD_MAIN" -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null || true)"
if grep -q '^subsystem sftp' <<<"$SFTP_OUT"; then
  echo "  PASS: global config intact (sftp subsystem present for user=root)"
else
  echo "  FAIL: Match block leaked into global config"; fails=$((fails+1))
fi

echo "== sudoers boundary =="
IFS='|' read -ra DIAG_CMDS <<< "$DIAG_ALLOW"
if (( ${#DIAG_CMDS[@]} )); then
  echo "  deployed DIAG argv (${#DIAG_CMDS[@]} grants):"
  printf '    - %s\n' "${DIAG_CMDS[@]}"
else
  echo "  NOTE: no DIAG grants deployed"
fi
if command -v runuser >/dev/null 2>&1 && (( ${#DIAG_CMDS[@]} )); then
  if runuser -u hermes -- env SSH_ORIGINAL_COMMAND="${DIAG_CMDS[0]}" "$WRAPPER" >/dev/null 2>&1; then
    echo "  PASS: first DIAG argv runs as hermes (sudo exact-argv path live)"
  else
    echo "  FAIL: first DIAG argv failed: ${DIAG_CMDS[0]}"; fails=$((fails+1))
  fi
  if runuser -u hermes -- env SSH_ORIGINAL_COMMAND="x-mutated ${DIAG_CMDS[0]}" "$WRAPPER" >/dev/null 2>&1; then
    echo "  FAIL: mutated DIAG argv reached the host"; fails=$((fails+1))
  else
    echo "  PASS: mutated DIAG argv falls to the jailed branch and fails"
  fi
fi

echo "== log readability (honest report, not an assertion) =="
OUT="$(runuser -u hermes -- "$BIN_DIR"/journalctl -n 1 --no-pager 2>&1 || true)"
if [[ "$OUT" != *"No journal files were found"* && "$OUT" != *"not found"* ]]; then
  echo "  journalctl (as hermes): readable"
else
  echo "  journalctl (as hermes): NOT readable / no journal files (volatile journald?)"
fi
for f in /var/log/syslog /var/log/messages /var/log/auth.log; do
  if [[ -f "$f" ]]; then
    if runuser -u hermes -- head -c 1 "$f" >/dev/null 2>&1; then
      echo "  $f: readable as hermes"
    else
      echo "  $f: exists but NOT readable as hermes"
    fi
  fi
done

echo
if (( fails )); then
  echo "VERIFY RESULT: $fails failure(s)"; exit 1
fi
echo "VERIFY RESULT: all pass"
