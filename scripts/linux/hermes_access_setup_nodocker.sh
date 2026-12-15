#!/usr/bin/env bash
# shellcheck disable=SC2016
# (single-quoted strings containing $ are deliberate: they generate wrapper
#  code where $SSH_ORIGINAL_COMMAND must expand at RUN time, not now)
# =============================================================================
# hermes_access_setup_nodocker.sh
# Least-privilege SSH access for ONE remote Linux server WITHOUT Docker
# (small boards, DietPi, appliances where a Docker jail is impossible or
# wasteful). Same 3-layer architecture as hermes_access_setup.sh:
#
#   1. Account  = key-only, command= backstop on the authorized_keys line.
#   2. Shell    = ForceCommand wrapper. The "sandboxed branch" is a RESTRICTED
#                 BASH (rbash) environment: PATH locked to a root-owned
#                 /usr/local/hermes-bin of curated read-only symlinks
#                 (cat, ls, grep, df, free, journalctl, ...). rbash forbids
#                 command names containing '/', output redirection, and
#                 changing PATH/SHELL — so the account can only run binaries
#                 exposed in that directory, all of which are read-only tools
#                 (tee can write only where the uid already has permission).
#                 This is CONFINEMENT-LITE: weaker than the Docker jail
#                 (no read-only rootfs, no network isolation). It stops
#                 accidents and casual escalation, not a determined root-only
#                 attack. The sudoers allowlist below remains the power gate.
#   3. Host power = ONLY an exact sudoers argv allowlist (fixed-argv
#                 diagnostics + SMART/MD generators). No shells, no writers,
#                 no smartctl/mdadm outside their pinned read-only argv.
#
# FAIL-CLOSED ORDER: wrapper/sudoers (validated) -> sshd drop-in (validated,
# 'Match all'-terminated, reloaded) -> account + key LAST. If any step dies
# there is nothing to log into.
#
# NOT implemented here (deliberately): ACT tier, CONFIG_DIRS, RO_DIRS.
# Those need Docker bind mounts or ACL tooling; add them to this script only
# if a no-Docker box genuinely needs them.
#
# Idempotent: safe to re-run (rewrites wrapper/sudoers/sshd/account config).
#
# Usage (as root ON the server):
#   sudo env HERMES_PUBKEY="ssh-ed25519 AAAA..." bash hermes_access_setup_nodocker.sh
#   sudo env HERMES_PUBKEY="..." DIAG_ALLOW="/usr/bin/journalctl -b -1 --no-pager" \
#        bash hermes_access_setup_nodocker.sh
#   SMART_DEVS=auto / MD_DEVS=auto supported exactly like the Docker script.
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# EDIT THIS BLOCK PER SERVER
HERMES_UID="${HERMES_UID:-3720}"
HERMES_GID="${HERMES_GID:-3720}"
HERMES_ACCESS_HOME="${HERMES_ACCESS_HOME:-/srv/hermes}"  # target account home (never Hermes Agent's HERMES_HOME)
WS_DATA="${WS_DATA:-$HERMES_ACCESS_HOME/data}"          # writable scratch (uid-owned)
BIN_DIR="${BIN_DIR:-/usr/local/hermes-bin}"      # jailed PATH (root-owned)
WRAPPER="${WRAPPER:-/usr/local/bin/hermes-shell}"
SUDOERS_FILE="${SUDOERS_FILE:-/etc/sudoers.d/hermes}"
SSHD_DROPIN_DIR="${SSHD_DROPIN_DIR:-/etc/ssh/sshd_config.d}"
SSHD_MAIN="${SSHD_MAIN:-/etc/ssh/sshd_config}"
MANIFEST="${MANIFEST:-/etc/hermes-access.env}"
DIAG_ALLOW="${DIAG_ALLOW:-}"     # pipe-separated FIXED-ARGV host diagnostics
DIAG_BIN_ALLOWLIST="iostat pidstat sar mpstat vmstat smbstatus nfsstat nfsiostat dmesg ss journalctl lsof"
SMART_DEVS="${SMART_DEVS:-}"     # block devices or 'auto' (needs smartmontools)
MD_DEVS="${MD_DEVS:-}"           # md arrays or 'auto' (needs mdadm)
BIN_SYMLINKS="${BIN_SYMLINKS:-cat ls head tail grep egrep fgrep df free uptime wc du uname id hostname ps journalctl tee}"
                                 # curated escape-free read-only set for the
                                 # rbash PATH. NEVER add: find, awk, perl,
                                 # python, bash, sh, ssh, scp, tar, sed,
                                 # xargs, make, compilers, package managers,
                                 # systemctl, mount, shutdown/reboot.
HERMES_PUBKEY="${HERMES_PUBKEY:-}"               # required
KEY_OPTS="${KEY_OPTS:-no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc}"
SSHD_DROPIN="$SSHD_DROPIN_DIR/hermes.conf"       # derived
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# Prereqs + validation (fail before touching anything)
# -----------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || { echo "ABORT: run as root"; exit 1; }
command -v visudo >/dev/null || { echo "ABORT: sudo/visudo not installed (apt install sudo)"; exit 1; }
command -v sshd >/dev/null || { echo "ABORT: sshd not installed"; exit 1; }
[[ -n "$(getent group systemd-journal 2>/dev/null || true)" ]] || \
  echo "NOTE: no systemd-journal group on this host (journald absent?)"
SSH="sshd"
if [[ $EUID -ne 0 ]] && command -v sudo >/dev/null && sudo -n true 2>/dev/null; then
  SSH="sudo -n sshd"
fi

if [[ -z "$HERMES_PUBKEY" ]]; then
  echo "ABORT: set HERMES_PUBKEY to the target account's OpenSSH public key"; exit 1
fi
[[ "$HERMES_PUBKEY" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh.com)\ [A-Za-z0-9+/=]+ ]] || {
  echo "ABORT: HERMES_PUBKEY does not look like an OpenSSH public key"; exit 1;
}

# A pre-existing hermes account/group must match our constants.
if id hermes >/dev/null 2>&1; then
  [[ "$(id -u hermes)" == "$HERMES_UID" ]] || {
    echo "ABORT: existing 'hermes' user has uid $(id -u hermes), header says $HERMES_UID"; exit 1; }
fi
if getent group hermes >/dev/null; then
  [[ "$(getent group hermes | cut -d: -f3)" == "$HERMES_GID" ]] || {
    echo "ABORT: existing 'hermes' group has gid $(getent group hermes | cut -d: -f3), header says $HERMES_GID"; exit 1; }
fi

# DIAG_ALLOW validation: identical contract to the Docker script.
DIAG_CMDS=()
if [[ -n "${DIAG_ALLOW:-}" ]]; then
  IFS='|' read -ra _diag_raw <<< "$DIAG_ALLOW"
  _diag_re='^[/A-Za-z0-9._ -]+$'
  for _c in "${_diag_raw[@]}"; do
    [[ -n "$_c" ]] || continue
    if [[ "$_c" =~ ^[[:space:]]|[[:space:]]$ ]]; then
      echo "ABORT: DIAG_ALLOW entry has leading/trailing whitespace: '$_c'"; exit 1
    fi
    [[ "$_c" == /* ]] || { echo "ABORT: DIAG_ALLOW entry must start with an absolute path: '$_c'"; exit 1; }
    [[ "$_c" =~ ${_diag_re} ]] || { echo "ABORT: DIAG_ALLOW entry has forbidden characters (allowed: [A-Za-z0-9/._ -]): '$_c'"; exit 1; }
    _dbin="${_c%% *}"; _dbase="${_dbin##*/}"
    case " $DIAG_BIN_ALLOWLIST " in
      *" $_dbase "*) ;;
      *) echo "ABORT: DIAG first token '$_dbase' is not in the diagnostic allowlist"; exit 1 ;;
    esac
    [[ -x "$_dbin" ]] || { echo "ABORT: DIAG binary '$_dbin' not executable on this host - install the tool first"; exit 1; }
    DIAG_CMDS+=("$_c")
  done
  (( ${#DIAG_CMDS[@]} )) || { echo "ABORT: DIAG_ALLOW set but contained no valid commands"; exit 1; }
fi

# SMART_DEVS / MD_DEVS generators (same as the Docker script).
if [[ -n "${SMART_DEVS:-}" ]]; then
  SMART_BIN="$(command -v smartctl || true)"
  [[ -n "$SMART_BIN" ]] || { echo "ABORT: SMART_DEVS set but smartctl missing - install smartmontools first"; exit 1; }
  if [[ "$SMART_DEVS" == "auto" ]]; then
    _scan_out="$($SMART_BIN --scan-open 2>/dev/null || true)"
    _auto_devs=""
    while IFS= read -r _sl; do
      [[ -z "${_sl:-}" ]] && continue
      _sd="${_sl%% *}"
      if [[ -b "$_sd" ]]; then
        _auto_devs+="$_sd "
      elif [[ "$_sd" =~ ^/dev/nvme[0-9]+$ ]]; then
        for _nsd in "$_sd"n*; do
          if [[ -b "$_nsd" && "$_nsd" =~ ^/dev/nvme[0-9]+n[0-9]+$ ]]; then
            _auto_devs+="$_nsd "
          fi
        done
      fi
    done <<<"$_scan_out"
    SMART_DEVS="$(printf '%s\n' $_auto_devs | sort -u | tr '\n' ' ')"
    SMART_DEVS="${SMART_DEVS% }"
    echo "SMART auto-scan found: ${SMART_DEVS:-<none>}"
  fi
  _saw_smart=0
  read -ra _smart_arr <<< "${SMART_DEVS:-}"
  for dev in "${_smart_arr[@]}"; do
    [[ -b "$dev" ]] || { echo "ABORT: SMART_DEVS entry '$dev' is not a block device"; exit 1; }
    DIAG_CMDS+=("$SMART_BIN -x $dev")
    _saw_smart=1
  done
  (( _saw_smart )) || { echo "ABORT: SMART_DEVS resolved to zero devices (nothing scannable?)"; exit 1; }
  DIAG_CMDS+=("$SMART_BIN --scan-open")
fi
if [[ -n "${MD_DEVS:-}" ]]; then
  MDADM_BIN="$(command -v mdadm || true)"
  [[ -n "$MDADM_BIN" ]] || { echo "ABORT: MD_DEVS set but mdadm missing - install mdadm first"; exit 1; }
  if [[ "$MD_DEVS" == "auto" ]]; then
    MD_DEVS="$(awk '/^md[0-9]+[[:space:]]*:/ {sub(/:$/, "", $1); print "/dev/"$1}' /proc/mdstat | sort -u | tr '\n' ' ')"
    MD_DEVS="${MD_DEVS% }"
    echo "MD auto-scan found: ${MD_DEVS:-<none>}"
  fi
  _saw_md=0
  read -ra _md_arr <<< "${MD_DEVS:-}"
  for dev in "${_md_arr[@]}"; do
    [[ "${dev##*/}" =~ ^md[0-9]+$ ]] || { echo "ABORT: MD_DEVS entry '$dev' is not an md array"; exit 1; }
    [[ -b "$dev" ]] || { echo "ABORT: MD_DEVS entry '$dev' is not a block device"; exit 1; }
    DIAG_CMDS+=("$MDADM_BIN --detail $dev")
    _saw_md=1
  done
  (( _saw_md )) || { echo "ABORT: MD_DEVS resolved to zero md arrays (none in /proc/mdstat?)"; exit 1; }
fi
if (( ${#DIAG_CMDS[@]} )); then
  DIAG_ALLOW="$(IFS='|'; echo "${DIAG_CMDS[*]}")"
fi

echo "[0/6] inputs validated"

# -----------------------------------------------------------------------------
# 1. Account-independent groundwork: scratch dir + jailed PATH directory.
#    (Directory + symlinks BEFORE the account exists; root-owned 755, so the
#    later hermes account can write nowhere inside it.)
# -----------------------------------------------------------------------------
mkdir -p "$WS_DATA"
mkdir -p "$BIN_DIR"
chmod 755 "$BIN_DIR"; chown root:root "$BIN_DIR"
_ok_bins=""; _skip_bins=""
for b in $BIN_SYMLINKS; do
  _p="$(command -v "$b" 2>/dev/null || true)"
  if [[ -n "$_p" && -x "$_p" ]]; then
    ln -sfn "$_p" "$BIN_DIR/$b"
    _ok_list="${_ok_list:-}${_ok_list:+ }$b"
  else
    _skip_list="${_skip_list:-}${_skip_list:+ }$b"
  fi
done
echo "      jailed PATH $BIN_DIR -> ${_ok_list:-<EMPTY>}${_skip_list:+   (skipped, absent:${_skip_list})}"
[[ -n "${_ok_list:-}" ]] || { echo "ABORT: jailed PATH resolved to zero binaries"; exit 1; }
echo "[1/6] scratch $WS_DATA + jailed PATH ready"

# -----------------------------------------------------------------------------
# 2. Wrapper + sudoers (single source of truth: generated from DIAG_CMDS).
# -----------------------------------------------------------------------------
mkdir -p "$(dirname "$WRAPPER")"
SUDO_BIN="$(command -v sudo || true)"
[[ -n "$SUDO_BIN" ]] || { echo "ABORT: sudo binary not found"; exit 1; }
TMP="$(mktemp)"
{
  echo '#!/bin/bash'
  echo '# Autogenerated by hermes_access_setup_nodocker.sh - ForceCommand target for the hermes SSH account.'
  echo '# Default branch: RESTRICTED bash (rbash) with PATH locked to '"$BIN_DIR"' (root-owned).'
  echo '# Do NOT widen PATH or add writer binaries - the restricted PATH IS the confinement.'
  echo "export HOME=$WS_DATA"
  echo "export PATH=$BIN_DIR"
  echo 'export PAGER=cat'
  echo 'unset BASH_ENV ENV'
  echo 'umask 027'
  echo 'if [ -n "$SSH_ORIGINAL_COMMAND" ]; then'
  echo '  case "$SSH_ORIGINAL_COMMAND" in'
  for c in "${DIAG_CMDS[@]}"; do
    echo "    \"$c\") exec $SUDO_BIN -n $c ;;"
  done
  echo '    *) exec /bin/bash -r -c "$SSH_ORIGINAL_COMMAND" ;;'
  echo '  esac'
  echo 'else'
  echo '  exec /bin/bash -r'
  echo 'fi'
} > "$TMP"
if ! bash -n "$TMP"; then rm -f "$TMP"; echo "ABORT: generated wrapper failed bash -n"; exit 1; fi
install -m 755 "$TMP" "$WRAPPER"; rm -f "$TMP"

TMP="$(mktemp)"
{
  echo "Defaults:hermes !requiretty"
  for c in "${DIAG_CMDS[@]}"; do
    echo "hermes ALL=(root) NOPASSWD: $c"
  done
} > "$TMP"
if ! visudo -cf "$TMP" >/dev/null; then
  rm -f "$TMP"
  echo "ABORT: generated sudoers failed visudo -cf - nothing installed"; exit 1
fi
install -m 440 "$TMP" "$SUDOERS_FILE"; rm -f "$TMP"
echo "[2/6] wrapper + sudoers installed (${#DIAG_CMDS[@]} exact-argv diagnostic grant(s))"

# -----------------------------------------------------------------------------
# 3. sshd drop-in (Match all terminator!) + Include sanity + validate + reload
# -----------------------------------------------------------------------------
mkdir -p "$SSHD_DROPIN_DIR"
mkdir -p /run/sshd
if ! grep -Eq "^[[:space:]]*Include[[:space:]]+$SSHD_DROPIN_DIR/[^/]*\.conf" "$SSHD_MAIN"; then
  echo "NOTE: $SSHD_MAIN lacks the drop-in Include line - adding it"
  FIRST_MATCH_LINE="$(grep -nE '^[[:space:]]*Match\b' "$SSHD_MAIN" | head -1 | cut -d: -f1 || true)"
  if [[ -n "${FIRST_MATCH_LINE:-}" ]]; then
    cp -a "$SSHD_MAIN" "${SSHD_MAIN}.hermes-bak"
    sed -i "${FIRST_MATCH_LINE}i Include $SSHD_DROPIN_DIR/*.conf" "$SSHD_MAIN"
  else
    cp -a "$SSHD_MAIN" "${SSHD_MAIN}.hermes-bak"
    printf '\nInclude %s/*.conf\n' "$SSHD_DROPIN_DIR" >> "$SSHD_MAIN"
  fi
fi

TMP="$(mktemp)"
{
  echo 'Match User hermes'
  echo '    PasswordAuthentication no'
  echo '    PubkeyAuthentication yes'
  echo '    AllowTcpForwarding no'
  echo '    AllowAgentForwarding no'
  echo '    X11Forwarding no'
  echo '    PermitTunnel no'
  echo '    PermitTTY yes'
  echo "    ForceCommand $WRAPPER"
  echo '    LogLevel VERBOSE'
  echo 'Match all'
} > "$TMP"
install -m 644 "$TMP" "$SSHD_DROPIN"; rm -f "$TMP"

if ! $SSH -t -f "$SSHD_MAIN"; then
  rm -f "$SSHD_DROPIN"
  echo "ABORT: sshd -t failed with the generated drop-in - removed it, daemon NOT reloaded"; exit 1
fi
if ! systemctl reload ssh 2>/dev/null && ! systemctl reload sshd 2>/dev/null; then
  echo "WARN: sshd reload failed - config is validated and on disk; reload manually (or it is socket-activated and applies on next connection)"
fi
echo "[3/6] sshd drop-in active (Match block terminated with 'Match all')"

# -----------------------------------------------------------------------------
# 4. Account + authorized_keys + log-reading groups - LAST (fail-closed)
# -----------------------------------------------------------------------------
getent group hermes >/dev/null || groupadd -g "$HERMES_GID" hermes
id hermes >/dev/null 2>&1 || \
  useradd -u "$HERMES_UID" -g "$HERMES_GID" -d "$HERMES_ACCESS_HOME" -s /bin/bash -M hermes
# Log access WITHOUT sudo: adm (classic syslog files) + systemd-journal (journald).
for _g in adm systemd-journal; do
  if getent group "$_g" >/dev/null 2>&1; then
    usermod -aG "$_g" hermes
  fi
done
mkdir -p "$HERMES_ACCESS_HOME/.ssh"
printf '%s %s\n' "command=\"$WRAPPER\",$KEY_OPTS" "$HERMES_PUBKEY" \
  > "$HERMES_ACCESS_HOME/.ssh/authorized_keys"
chmod 700 "$HERMES_ACCESS_HOME/.ssh"; chmod 600 "$HERMES_ACCESS_HOME/.ssh/authorized_keys"
chown "$HERMES_UID:$HERMES_GID" "$HERMES_ACCESS_HOME/.ssh" "$HERMES_ACCESS_HOME/.ssh/authorized_keys"
chmod 750 "$HERMES_ACCESS_HOME"; chown root:"$HERMES_GID" "$HERMES_ACCESS_HOME"
# scratch owned by the confined uid; everything else in home stays root-controlled
chown -R "$HERMES_UID:$HERMES_GID" "$WS_DATA"
echo "[4/6] account 'hermes' ready (adm/systemd-journal groups added) - key carries its own command= backstop"

# -----------------------------------------------------------------------------
# 5. Deploy manifest
# -----------------------------------------------------------------------------
{
  echo "# Generated by hermes_access_setup_nodocker.sh - sourced by hermes_verify_nodocker.sh / hermes_rollback_nodocker.sh"
  echo "MODE=nodocker"
  echo "HERMES_UID=$HERMES_UID"
  echo "HERMES_GID=$HERMES_GID"
  echo "HERMES_ACCESS_HOME=$HERMES_ACCESS_HOME"
  echo "WS_DATA=$WS_DATA"
  echo "BIN_DIR=$BIN_DIR"
  echo "WRAPPER=$WRAPPER"
  echo "SUDOERS_FILE=$SUDOERS_FILE"
  echo "SSHD_DROPIN=$SSHD_DROPIN"
  echo "SSHD_MAIN=$SSHD_MAIN"
  echo "DIAG_ALLOW=\"$DIAG_ALLOW\""
  echo "SMART_DEVS=\"${SMART_DEVS:-}\""
  echo "MD_DEVS=\"${MD_DEVS:-}\""
  echo "DEPLOYED_AT=$(date -Is)"
} > "$MANIFEST"
chmod 600 "$MANIFEST"
echo "[5/6] manifest written: $MANIFEST"

# -----------------------------------------------------------------------------
# 6. Post-deploy self-check
#    capture-then-grep (NEVER `sshd -T | grep -q` under pipefail: SIGPIPE rc 141).
# -----------------------------------------------------------------------------
mkdir -p /run/sshd
FC_OUT="$($SSH -T -f "$SSHD_MAIN" -C user=hermes,host=localhost,addr=127.0.0.1 2>/dev/null || true)"
if ! grep -q "^forcecommand $WRAPPER" <<<"$FC_OUT"; then
  echo "FAIL: sshd effective config has no ForceCommand for hermes"; exit 1
fi
SFTP_OUT="$($SSH -T -f "$SSHD_MAIN" -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null || true)"
if ! grep -q '^subsystem sftp' <<<"$SFTP_OUT"; then
  echo "FAIL: hermes Match block leaked into global sshd config (SFTP broken for other users)"; exit 1
fi
if command -v runuser >/dev/null 2>&1; then
  OUT="$(runuser -u hermes -- env SSH_ORIGINAL_COMMAND='id -u' "$WRAPPER" 2>/dev/null)" || {
    echo "FAIL: wrapper rbash branch did not run 'id -u'"; exit 1; }
  if [[ "$OUT" != "$HERMES_UID" ]]; then
    echo "FAIL: wrapper ran as '${OUT:-<empty>}', expected $HERMES_UID (rbash confinement not effective?)"; exit 1
  fi
  if runuser -u hermes -- env SSH_ORIGINAL_COMMAND='/bin/cat /etc/hostname' "$WRAPPER" >/dev/null 2>&1; then
    echo "FAIL: rbash allowed a slash-qualified command - confinement broken"; exit 1
  fi
  if (( ${#DIAG_CMDS[@]} )); then
    runuser -u hermes -- env SSH_ORIGINAL_COMMAND="${DIAG_CMDS[0]}" "$WRAPPER" >/dev/null 2>&1 || {
      echo "FAIL: first DIAG command did not run: ${DIAG_CMDS[0]}"; exit 1; }
    if runuser -u hermes -- env SSH_ORIGINAL_COMMAND="x-mutated ${DIAG_CMDS[0]}" "$WRAPPER" >/dev/null 2>&1; then
      echo "FAIL: mutated DIAG argv unexpectedly reached the host (sudoers too broad?)"; exit 1
    fi
  fi
else
  echo "WARN: runuser unavailable - skipped wrapper sanity check (run hermes_verify_nodocker.sh)"
fi
echo "[6/6] self-check passed: ForceCommand active, global config intact, rbash confined"
echo
echo "DONE. Next: bash hermes_verify_nodocker.sh   (read-only health check)"
echo "Rollback:  bash hermes_rollback_nodocker.sh (destructive; asks for confirmation)"
