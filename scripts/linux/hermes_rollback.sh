#!/usr/bin/env bash
# =============================================================================
# hermes_rollback.sh — UNINSTALL / remove the Hermes sandbox from this host.
#
# This is the DESTRUCTIVE script. It removes:
#   the authorized_keys credential (FIRST - nothing can log in after this),
#   the sandbox container, the sudoers allowlist, the wrapper, the sshd
#   drop-in, the hermes account + group, and the deploy manifest.
#   /srv/hermes data is KEPT (delete manually when certain).
#
# Usage (as root ON the server):
#   sudo bash hermes_rollback.sh            # interactive: shows a summary and
#                                           # asks you to type UNINSTALL
#   sudo bash hermes_rollback.sh -y         # non-interactive (automation)
#
# Exit codes: 0 = rolled back cleanly, 1 = INCOMPLETE (see FAILED lines),
#             2 = aborted before doing anything.
#
# For a READ-ONLY health check use hermes_verify.sh instead — that one can
# never uninstall anything.
#
# Constants come from /etc/hermes-access.env (written at deploy time).
# =============================================================================
set -uo pipefail

[[ $EUID -eq 0 ]] || { echo "ABORT: run as root"; exit 2; }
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
HERMES_ACCESS_HOME="${HERMES_ACCESS_HOME:-/srv/hermes}"
WRAPPER="${WRAPPER:-/usr/local/bin/hermes-shell}"
SUDOERS_FILE="${SUDOERS_FILE:-/etc/sudoers.d/hermes}"
SSHD_DROPIN="${SSHD_DROPIN:-/etc/ssh/sshd_config.d/hermes.conf}"
SSHD_MAIN="${SSHD_MAIN:-/etc/ssh/sshd_config}"
ACT_TIER="${ACT_TIER:-0}"
DIAG_ALLOW="${DIAG_ALLOW:-}"
RO_DIRS="${RO_DIRS:-}"
CONFIG_DIRS="${CONFIG_DIRS:-}"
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

# ---- confirmation: this is destructive, make sure it is deliberate ----------
if [[ "${1:-}" != "-y" ]]; then
  echo "This will UNINSTALL the Hermes sandbox from this host:"
  echo "  - SSH credential : $HERMES_ACCESS_HOME/.ssh/authorized_keys  (removed FIRST)"
  echo "  - container      : $WS"
  echo "  - sudoers        : $SUDOERS_FILE"
  echo "  - wrapper        : $WRAPPER"
  echo "  - sshd drop-in   : $SSHD_DROPIN"
  echo "  - account/group  : hermes ($HERMES_UID)"
  echo "  - manifest       : $MANIFEST"
  echo "  - KEPT           : $HERMES_ACCESS_HOME data (rm -rf manually when certain)"
  if [[ -n "${CONFIG_DIRS:-}" || -n "${RO_DIRS:-}" ]]; then
    echo "  - KEPT (ACLs)    : u:$HERMES_UID grants on ${CONFIG_DIRS:-}${RO_DIRS:-}"
    echo "                    remove later with: setfacl -R -x u:$HERMES_UID <dir>"
  fi
  echo "  (deployed ${DEPLOYED_AT:-unknown}, ACT_TIER=$ACT_TIER)"
  read -r -p "Type UNINSTALL to continue (or re-run with -y): " REPLY
  if [[ "$REPLY" != "UNINSTALL" ]]; then
    echo "Aborted - nothing was touched."
    exit 2
  fi
fi

# =============================================================================
echo "== Rollback (credential first; every step reported) =="
INCOMPLETE=0
# 1. Credential FIRST: with authorized_keys gone nothing can log in, even if
#    every later step fails (docker down, userdel stuck, sshd reload error).
if [[ -f "$HERMES_ACCESS_HOME/.ssh/authorized_keys" ]]; then
  if rm -f "$HERMES_ACCESS_HOME/.ssh/authorized_keys"; then echo "  ok: authorized_keys removed"
  else echo "  FAILED: removing authorized_keys"; INCOMPLETE=1; fi
else
  echo "  note: no authorized_keys present"
fi
# 2. Container (kills the uid-$HERMES_UID sandbox process with it)
if command -v docker >/dev/null; then
  if docker rm -f "$WS" >/dev/null 2>&1; then echo "  ok: container '$WS' removed"
  else echo "  FAILED: docker rm -f '$WS' (daemon down? remove manually later)"; INCOMPLETE=1; fi
else
  echo "  note: docker CLI missing - remove container '$WS' manually if the daemon returns"
fi
# 3. Generated config (paths from the manifest)
for f in "$SUDOERS_FILE" "$WRAPPER" "$SSHD_DROPIN"; do
  if [[ -e "$f" ]]; then
    if rm -f "$f"; then echo "  ok: removed $f"; else echo "  FAILED: removing $f"; INCOMPLETE=1; fi
  else
    echo "  note: $f not present"
  fi
done
# 4. sshd: validate BEFORE reloading (privsep dir ensured at script top)
if $SSH -t -f "$SSHD_MAIN" 2>/dev/null; then
  if systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null; then
    echo "  ok: sshd reloaded"
  else
    echo "  note: sshd reload failed (socket-activated? config is valid and on disk)"
  fi
else
  echo "  FAILED: sshd -t invalid after removal - NOT reloading, fix manually"; INCOMPLETE=1
fi
# 5. Account + group
if id hermes >/dev/null 2>&1; then
  if userdel hermes; then echo "  ok: user 'hermes' removed ($HERMES_ACCESS_HOME kept deliberately)"
  else echo "  FAILED: userdel hermes"; INCOMPLETE=1; fi
else
  echo "  note: user 'hermes' not present"
fi
if getent group hermes >/dev/null; then
  groupdel hermes && echo "  ok: group 'hermes' removed" || echo "  note: groupdel hermes failed"
fi
rm -f "$MANIFEST" >/dev/null 2>&1 && echo "  ok: manifest removed"
if [[ $INCOMPLETE -eq 0 ]]; then
  echo "Rolled back cleanly. Data kept: $HERMES_ACCESS_HOME (rm -rf it yourself when certain)."
  exit 0
else
  echo "Rollback INCOMPLETE - see FAILED lines above. Do not assume access is gone until each is resolved."
  exit 1
fi
