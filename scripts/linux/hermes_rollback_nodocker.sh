#!/usr/bin/env bash
# =============================================================================
# hermes_rollback_nodocker.sh — UNINSTALL the no-Docker hermes access package.
# DESTRUCTIVE. Run as root ON the box:  sudo bash hermes_rollback_nodocker.sh
# Asks to type UNINSTALL (or pass -y for automation — not recommended).
# Order: credential FIRST, then wrapper/sudoers/sshd, then the account.
# Plain `userdel` (NO -r): /srv/hermes data stays on disk for review.
# =============================================================================
set -euo pipefail
MANIFEST="${MANIFEST:-/etc/hermes-access.env}"
[[ $EUID -eq 0 ]] || { echo "ABORT: run as root"; exit 1; }
[[ -f "$MANIFEST" ]] || { echo "ABORT: manifest $MANIFEST missing - nothing to roll back"; exit 1; }
unset HERMES_HOME  # legacy manifests stored the account home under HERMES_HOME
# shellcheck disable=SC1090
source "$MANIFEST"
if [[ -z "${HERMES_ACCESS_HOME:-}" && -n "${HERMES_HOME:-}" ]]; then
  HERMES_ACCESS_HOME="$HERMES_HOME"  # pre-rename manifest compatibility
fi
[[ "${MODE:-}" == "nodocker" ]] || { echo "ABORT: manifest MODE=${MODE:-<unset>} is not nodocker"; exit 1; }

if [[ "${1:-}" != "-y" ]]; then
  echo "This removes the hermes SSH access, wrapper, sudoers, sshd drop-in and account on this host."
  printf 'Type UNINSTALL to confirm: '
  read -r ans
  [[ "$ans" == "UNINSTALL" ]] || { echo "aborted"; exit 1; }
fi

fails=0
step() { # step <ok-msg> <fail-msg> <command...>
  local ok="$1" fail="$2"; shift 2
  if "$@" >/dev/null 2>&1; then echo "  OK: $ok"; else echo "  FAILED: $fail"; fails=$((fails+1)); fi
}

echo "[1/5] credential first"
if [[ -f "$HERMES_ACCESS_HOME/.ssh/authorized_keys" ]]; then
  step "authorized_keys emptied" "could not empty authorized_keys" \
    bash -c "printf '# rolled back %s\n' \"\$(date -Is)\" > '$HERMES_ACCESS_HOME/.ssh/authorized_keys' && chmod 600 '$HERMES_ACCESS_HOME/.ssh/authorized_keys'"
fi

echo "[2/5] sudoers"
step "sudoers file removed" "could not remove $SUDOERS_FILE" rm -f "$SUDOERS_FILE"

echo "[3/5] wrapper + jailed PATH"
step "wrapper removed"   "could not remove $WRAPPER" rm -f "$WRAPPER"
step "jailed PATH removed" "could not remove $BIN_DIR (non-empty?)" rm -rf "$BIN_DIR"

echo "[4/5] sshd drop-in"
if [[ -f "$SSHD_DROPIN" ]]; then
  step "drop-in removed" "could not remove $SSHD_DROPIN" rm -f "$SSHD_DROPIN"
  mkdir -p /run/sshd
  if sshd -t -f "$SSHD_MAIN" >/dev/null 2>&1; then
    step "sshd reload" "sshd reload failed (config is on disk; reload manually)" \
      bash -c "systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null"
  else
    echo "  FAILED: sshd -t failed after drop-in removal - restore from ${SSHD_MAIN}.hermes-bak if present"
    fails=$((fails+1))
  fi
else
  echo "  OK: no drop-in present"
fi

echo "[5/5] account"
if id hermes >/dev/null 2>&1; then
  step "hermes removed (plain userdel, /srv/hermes kept)" "userdel failed" userdel hermes
fi
step "hermes group removed" "groupdel failed (in use?)" groupdel hermes
if [[ "$fails" -eq 0 ]]; then
  echo "ROLLBACK COMPLETE. /srv/hermes (incl. data + manifest) left in place for review."
else
  echo "ROLLBACK INCOMPLETE: $fails step(s) failed - fix manually."; exit 1
fi
