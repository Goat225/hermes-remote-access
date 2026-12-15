#!/usr/bin/env bash
# shellcheck disable=SC2016
# (single-quoted strings containing $ are deliberate: they generate wrapper
#  code where $SSH_ORIGINAL_COMMAND must expand at RUN time, not now)
# =============================================================================
# hermes_access_setup.sh
# Grant the Hermes agent a least-privilege SSH account + sandboxed container
# on ONE remote Linux server (rootful Docker).
#
#  MONITOR tier (default): /var/log:ro (with adm + systemd-journal group
#                          access), host stats via /proc, --network none,
#                          confined scratch /workspace:rw, resource-capped.
#  ACT tier   (ACT_TIER=1): + edit specific config dirs (POSIX ACLs, app
#                          ownership preserved) + exact per-container
#                          `docker restart` allowlist (NO broad docker/sudo).
#
# FAIL-CLOSED ORDERING: container -> wrapper/sudoers (validated) -> sshd
# (validated + reloaded) -> account + key LAST. If any step fails there is
# nothing to log into. The sshd Match block is reloaded while the account does
# not exist yet, and the key itself carries a command= backstop.
#
# Idempotent: safe to re-run (recreates the container, rewrites all generated
# config and authorized_keys from one source of truth).
#
# Usage (as root ON the server):
#   sudo bash hermes_access_setup.sh                                  # MONITOR
#   sudo ACT_TIER=1 RESTART_ALLOW="app1 app2" \
#        CONFIG_DIRS="/srv/appdata/app1 /srv/appdata/app2" \
#        bash hermes_access_setup.sh                                  # ACT
#
# The public key comes from $HERMES_PUBKEY (required; no working-directory fallback).
# =============================================================================
set -euo pipefail

# -----------------------------------------------------------------------------
# EDIT THIS BLOCK PER SERVER
# All constants are env-overridable with the canonical values as defaults:
# edit this block OR pass env vars - both are equivalent (set -u safe).
HERMES_UID="${HERMES_UID:-3720}"   # dedicated UID; avoid 1000 (first human user)
HERMES_GID="${HERMES_GID:-3720}"
HERMES_ACCESS_HOME="${HERMES_ACCESS_HOME:-/srv/hermes}"  # target account home (never Hermes Agent's HERMES_HOME)
WS="${WS:-hermes-ws}"              # container name
IMAGE="${IMAGE:-python:3.12-slim}" # mutable tag -- pin by digest for reproducibility:
                                #   docker images --digests python |
                                #   awk '$2=="3.12-slim"{print "IMAGE=python:3.12-slim@"$3}'
                                # then export IMAGE=python:3.12-slim@sha256:...
DOCKER_BIN="${DOCKER_BIN:-/usr/bin/docker}"  # pinned in BOTH wrapper and sudoers argv
WRAPPER="${WRAPPER:-/usr/local/bin/hermes-shell}"
SUDOERS_FILE="${SUDOERS_FILE:-/etc/sudoers.d/hermes}"
SSHD_DROPIN_DIR="${SSHD_DROPIN_DIR:-/etc/ssh/sshd_config.d}"
SSHD_MAIN="${SSHD_MAIN:-/etc/ssh/sshd_config}"
MANIFEST="${MANIFEST:-/etc/hermes-access.env}"
ACT_TIER="${ACT_TIER:-0}"       # strictly 0 or 1
CONTAINER_MEMORY="${CONTAINER_MEMORY:-256m}"  # sandbox resource caps
CONTAINER_CPUS="${CONTAINER_CPUS:-1}"
CONTAINER_PIDS="${CONTAINER_PIDS:-64}"
RESTART_ALLOW="${RESTART_ALLOW:-}"                    # ACT only, e.g. "app1 app2"
CONFIG_DIRS="${CONFIG_DIRS:-/srv/appdata/app1/config /srv/appdata/app2/config}"  # ACT only, space-separated absolute paths
DIAG_ALLOW="${DIAG_ALLOW:-}"   # pipe-separated FIXED-ARGV host diagnostics, e.g.
                               # "$(command -v iostat) -x 1 3|$(command -v smbstatus)".
                               # They run on the HOST as root via exact-argv
                               # sudoers (NOT in the jail): the jail has its own
                               # PID namespace, so per-process IO (pidstat -d),
                               # samba client state (smbstatus), journald queries
                               # are invisible from inside. First token basename
                               # MUST be in DIAG_BIN_ALLOWLIST; no shell metachars
                               # and no ':' (visudo); wrapper case pattern and
                               # sudoers argv are generated from the SAME string.
DIAG_BIN_ALLOWLIST="iostat pidstat sar mpstat vmstat smbstatus nfsstat nfsiostat dmesg ss journalctl lsof"
                               # hard-coded: read-only diagnostic tools only.
                               # NEVER add shells, interpreters, file writers,
                               # smartctl or mdadm (those have state-changing
                               # modes - use SMART_DEVS / MD_DEVS instead).
RO_DIRS="${RO_DIRS:-}"         # pipe-separated host dirs exposed READ-ONLY in
                               # the jail at /rologs/<basename>. Pipe, not space:
                               # paths may contain spaces (Plex "Application
                               # Support"). rX ACLs + default ACL (rotation-safe)
                               # + a :ro bind mount as a second enforcement layer.
SMART_DEVS="${SMART_DEVS:-}"   # space-separated block devices for SMART checks,
                               # or "auto" to detect at deploy time via
                               # smartctl --scan-open. Generates one read-only
                               # "smartctl -x <dev>" DIAG entry per device (health
                               # verdict, attribute values, error/self-test logs)
                               # plus "smartctl --scan-open" for discovery after
                               # hardware changes. Needs smartmontools.
MD_DEVS="${MD_DEVS:-}"         # space-separated md arrays (e.g. /dev/md127), or
                               # "auto" to detect from /proc/mdstat. Generates
                               # one read-only "mdadm --detail <array>" entry.
                               # Needs mdadm. /proc/mdstat itself is readable
                               # from the jail without any of this.
HERMES_PUBKEY="${HERMES_PUBKEY:-}"                    # required
KEY_OPTS="${KEY_OPTS:-no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc}"
                                # deliberately NOT `restrict`: that implies
                                # no-pty and would kill the interactive branch
SSHD_DROPIN="$SSHD_DROPIN_DIR/hermes.conf"   # derived, not independently settable
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# Prereqs + strict input validation (fail before touching anything)
# -----------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || { echo "ABORT: run as root"; exit 1; }
command -v docker >/dev/null || { echo "ABORT: docker not installed"; exit 1; }
[[ -x "$DOCKER_BIN" ]] || { echo "ABORT: $DOCKER_BIN not found - edit DOCKER_BIN in the header"; exit 1; }
docker info >/dev/null 2>&1 || { echo "ABORT: docker daemon not reachable"; exit 1; }
command -v visudo >/dev/null || { echo "ABORT: sudo/visudo not installed"; exit 1; }
command -v sshd >/dev/null || { echo "ABORT: sshd not installed"; exit 1; }
# sshd -t/-T read root-owned host keys: when not already root, run via sudo.
SSH="sshd"
if [[ $EUID -ne 0 ]] && command -v sudo >/dev/null && sudo -n true 2>/dev/null; then
  SSH="sudo -n sshd"
fi

case "$ACT_TIER" in
  0|1) ;;
  *) echo "ABORT: ACT_TIER must be 0 or 1 (got '$ACT_TIER')"; exit 1 ;;
esac

PUBKEY_LIB="$(dirname "${BASH_SOURCE[0]}")/hermes_pubkey_lib.sh"
[[ -r "$PUBKEY_LIB" ]] || { echo "ABORT: missing helper $PUBKEY_LIB"; exit 1; }
# shellcheck source=hermes_pubkey_lib.sh disable=SC1091
. "$PUBKEY_LIB"
validate_hermes_pubkey "$HERMES_PUBKEY" || exit 1

read -ra RESTART_CONTAINERS <<< "${RESTART_ALLOW:-}"
read -ra CONFIG_DIR_ARRAY <<< "${CONFIG_DIRS:-}"

if (( ACT_TIER )); then
  if [[ -z "$RESTART_ALLOW" ]]; then
    echo "WARN: ACT_TIER=1 but RESTART_ALLOW empty - Hermes will have NO restart power." >&2
  fi
  for c in "${RESTART_CONTAINERS[@]}"; do
    [[ "$c" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || {
      echo "ABORT: invalid container name in RESTART_ALLOW: '$c'"; exit 1; }
  done
  for d in "${CONFIG_DIR_ARRAY[@]}"; do
    [[ "$d" == /* ]] || { echo "ABORT: CONFIG_DIRS entries must be absolute paths: '$d'"; exit 1; }
    if [[ "$d" == /srv/appdata/app1/config || "$d" == /srv/appdata/app2/config ]]; then
      echo "ABORT: CONFIG_DIRS still contains the placeholder '$d' - set CONFIG_DIRS=\"...\" for this server"; exit 1
    fi
    [[ -d "$d" ]] || { echo "ABORT: CONFIG_DIRS entry '$d' does not exist - refusing to create app config paths"; exit 1; }
  done
  # bind mounts are keyed by basename: duplicates would silently shadow
  declare -A _seen=()
  for d in "${CONFIG_DIR_ARRAY[@]}"; do
    b="$(basename "$d")"
    if [[ -n "${_seen[$b]:-}" ]]; then
      echo "ABORT: duplicate basename '$b' in CONFIG_DIRS - /configs/ mounts would collide"; exit 1
    fi
    _seen[$b]=1
  done
  command -v setfacl >/dev/null || { echo "ABORT: ACT tier needs POSIX ACLs - install the 'acl' package"; exit 1; }
fi

# RO_DIRS: read-only extras for ANY tier (app logs outside /var/log etc).
# PIPE-separated so entries may contain spaces. Same rules as CONFIG_DIRS:
# absolute, existing, unique basenames (bind mounts are keyed by basename).
IFS='|' read -ra RO_DIR_ARRAY <<< "${RO_DIRS:-}"
declare -A _seen_ro=()
for d in "${RO_DIR_ARRAY[@]}"; do
  [[ "$d" == /* ]] || { echo "ABORT: RO_DIRS entries must be absolute paths: '$d'"; exit 1; }
  [[ -d "$d" ]] || { echo "ABORT: RO_DIRS entry '$d' does not exist - refusing to invent paths"; exit 1; }
  _rb="$(basename "$d")"
  if [[ -n "${_seen_ro[$_rb]:-}" ]]; then
    echo "ABORT: duplicate basename '$_rb' in RO_DIRS - /rologs/ mounts would collide"; exit 1
  fi
  _seen_ro[$_rb]=1
done
if (( ${#RO_DIR_ARRAY[@]} )); then
  command -v setfacl >/dev/null || { echo "ABORT: RO_DIRS needs POSIX ACLs - install the 'acl' package"; exit 1; }
fi

# DIAG_ALLOW: fixed-argv host diagnostics for ANY tier (see header). The jail
# cannot see host processes, so per-process IO attribution etc. MUST run host-
# side; the sudoers exact-argv gate is the confinement for these commands.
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

# SMART_DEVS / MD_DEVS: constrained generators for disk-health diagnostics.
# smartctl and mdadm are deliberately NOT in DIAG_BIN_ALLOWLIST (both have
# state-changing modes) - only the pinned read-only argv below can be deployed:
#   smartctl -x <device>   per detected/explicit device
#   smartctl --scan-open   device discovery (for later hardware changes)
#   mdadm --detail <array> per md array
# "auto" resolves at deploy time and the result is FROZEN into the manifest;
# re-run setup to refresh after a disk swap (until then the old argv just fails
# and falls to the jailed branch - fail-closed, never stale-open).
if [[ -n "${SMART_DEVS:-}" ]]; then
  SMART_BIN="$(command -v smartctl || true)"
  [[ -n "$SMART_BIN" ]] || { echo "ABORT: SMART_DEVS set but smartctl missing - install smartmontools first"; exit 1; }
  if [[ "$SMART_DEVS" == "auto" ]]; then
    # smartctl --scan-open lists the NVMe CONTROLLER (/dev/nvme0 - a CHAR
    # device, not block) on smartmontools builds that report controllers,
    # plus one line per SATA/SAS disk. Keep block devices verbatim, expand
    # NVMe controllers to their namespace block devices (smartctl -x works
    # on those), drop anything else non-block - the per-device -b gate
    # below would abort on it (fail-closed).
    _scan_out="$($SMART_BIN --scan-open 2>/dev/null || true)"
    _auto_devs=""
    while IFS= read -r _sl; do
      [[ -z "${_sl:-}" ]] && continue
      _sd="${_sl%% *}"
      if [[ -b "$_sd" ]]; then
        _auto_devs+="$_sd "
      elif [[ "$_sd" =~ ^/dev/nvme[0-9]+$ ]]; then
        for _nsd in "$_sd"n*; do
          # namespace block devices only - NOT their partitions (nvme0n1p1
          # reports the same SMART data as nvme0n1; keep the allowlist tight)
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
    [[ "${dev##*/}" =~ ^md[0-9]+$ ]] || { echo "ABORT: MD_DEVS entry '$dev' is not an md array (expected md[0-9]+)"; exit 1; }
    [[ -b "$dev" ]] || { echo "ABORT: MD_DEVS entry '$dev' is not a block device"; exit 1; }
    DIAG_CMDS+=("$MDADM_BIN --detail $dev")
    _saw_md=1
  done
  (( _saw_md )) || { echo "ABORT: MD_DEVS resolved to zero md arrays (none in /proc/mdstat?)"; exit 1; }
fi

# DOCKER_READ / DOCKER_LOGS: read-only docker visibility for ANY tier.
# docker is deliberately NOT in DIAG_BIN_ALLOWLIST (run/exec/cp/prune are
# host-root equivalents) - only these pinned read-only argv are deployable,
# generated here exactly like the SMART/MD generators above:
#   docker ps -a                living list of ALL containers (incl. new ones)
#   docker stats --no-stream    one-shot resource snapshot
#   docker logs --tail N --timestamps <name>   per-container tail, FROZEN at
#     deploy. DOCKER_LOGS=auto freezes every RUNNING container at re-run time;
#     containers added later are visible in `docker ps -a` immediately but
#     their LOGS need another re-run (fail-closed, same contract as a stale
#     SMART device argv).
# Container names are docker-legal [A-Za-z0-9_.-] - no ':' so visudo needs no
# escaping. `docker inspect` is deliberately NOT granted: it dumps container
# Env vars, a secrets channel the log grants don't open.
_DOCKER_NAME_RE='^[a-zA-Z0-9][a-zA-Z0-9_.-]*$'
_DLOG_TAIL="${DOCKER_LOG_TAIL:-200}"
[[ "$_DLOG_TAIL" =~ ^[0-9]+$ ]] || { echo "ABORT: DOCKER_LOG_TAIL must be a number (got '$_DLOG_TAIL')"; exit 1; }
case "${DOCKER_READ:-}" in
  1|y|yes|on|YES|ON)
    DIAG_CMDS+=("$DOCKER_BIN ps -a" "$DOCKER_BIN stats --no-stream")
    ;;
  ''|0|n|no|off|NO|OFF) ;;
  *) echo "ABORT: DOCKER_READ must be 1/yes/on or 0/no/off (got '$DOCKER_READ')"; exit 1 ;;
esac
case "${DOCKER_LOGS:-}" in
  ''|0|n|no|off|NO|OFF) ;;
  auto|AUTO)
    _saw_dlog=0
    while IFS= read -r _dc; do
      [[ -n "${_dc:-}" ]] || continue
      [[ "$_dc" =~ ${_DOCKER_NAME_RE} ]] || { echo "ABORT: running container name '$_dc' failed the docker-name regex - refusing"; exit 1; }
      DIAG_CMDS+=("$DOCKER_BIN logs --tail $_DLOG_TAIL --timestamps $_dc")
      _saw_dlog=1
    done < <("$DOCKER_BIN" ps --format '{{.Names}}')
    (( _saw_dlog )) || { echo "ABORT: DOCKER_LOGS=auto resolved to zero running containers (docker ps empty?)"; exit 1; }
    ;;
  *)
    _saw_dlog=0
    read -ra _dlog_arr <<< "$DOCKER_LOGS"
    _all_names="$("$DOCKER_BIN" ps -a --format '{{.Names}}')"
    for _dc in "${_dlog_arr[@]}"; do
      [[ "$_dc" =~ ${_DOCKER_NAME_RE} ]] || { echo "ABORT: DOCKER_LOGS entry '$_dc' is not a docker-legal container name"; exit 1; }
      grep -qx "$_dc" <<<"$_all_names" || { echo "ABORT: DOCKER_LOGS container '$_dc' not in 'docker ps -a' - refusing to freeze a phantom grant"; exit 1; }
      DIAG_CMDS+=("$DOCKER_BIN logs --tail $_DLOG_TAIL --timestamps $_dc")
      _saw_dlog=1
    done
    (( _saw_dlog )) || { echo "ABORT: DOCKER_LOGS set but resolved to zero containers"; exit 1; }
    ;;
esac
# Flatten the union (DIAG_ALLOW + generated) back into DIAG_ALLOW so the
# manifest, verify script and self-check all read ONE canonical string.
if (( ${#DIAG_CMDS[@]} )); then
  DIAG_ALLOW="$(IFS='|'; echo "${DIAG_CMDS[*]}")"
fi

# A pre-existing hermes account/group must match our constants, or every
# generated file would silently target the wrong principal.
if id hermes >/dev/null 2>&1; then
  [[ "$(id -u hermes)" == "$HERMES_UID" ]] || {
    echo "ABORT: existing 'hermes' user has uid $(id -u hermes), header says $HERMES_UID"; exit 1; }
fi
if getent group hermes >/dev/null; then
  [[ "$(getent group hermes | cut -d: -f3)" == "$HERMES_GID" ]] || {
    echo "ABORT: existing 'hermes' group has gid $(getent group hermes | cut -d: -f3), header says $HERMES_GID"; exit 1; }
fi

# Log-reading groups, resolved by GID at deploy time: group names may not
# exist inside the container image, but numeric GIDs carry through the bind
# mount exactly. Do not hardcode - adm=4 and systemd-journal=999 on Debian
# but not everywhere.
GROUP_ADDS=()
ADM_GID="$(getent group adm 2>/dev/null | cut -d: -f3 || true)"
JOURNAL_GID="$(getent group systemd-journal 2>/dev/null | cut -d: -f3 || true)"
if [[ -n "$ADM_GID" ]]; then GROUP_ADDS+=(--group-add "$ADM_GID"); fi
if [[ -n "$JOURNAL_GID" ]]; then GROUP_ADDS+=(--group-add "$JOURNAL_GID"); fi
echo "Log access groups: adm=${ADM_GID:-none} systemd-journal=${JOURNAL_GID:-none}"

echo "[0/7] inputs validated"

# -----------------------------------------------------------------------------
# 1. Persistent sandbox container (recreated; /workspace data survives on host)
# -----------------------------------------------------------------------------
mkdir -p "$HERMES_ACCESS_HOME/data"
VOLS=(-v "$HERMES_ACCESS_HOME/data:/workspace:rw" -v /var/log:/var/log:ro)
if (( ACT_TIER )); then
  for d in "${CONFIG_DIR_ARRAY[@]}"; do
    VOLS+=(-v "$d:/configs/$(basename "$d"):rw")
  done
fi
for d in "${RO_DIR_ARRAY[@]}"; do
  VOLS+=(-v "$d:/rologs/$(basename "$d"):ro")
done

docker rm -f "$WS" >/dev/null 2>&1 || true
docker create --name "$WS" \
  --restart unless-stopped \
  --user "$HERMES_UID:$HERMES_GID" \
  ${GROUP_ADDS[@]+"${GROUP_ADDS[@]}"} \
  --network none \
  --read-only \
  --cap-drop ALL \
  --security-opt no-new-privileges \
  --memory "$CONTAINER_MEMORY" --cpus "$CONTAINER_CPUS" --pids-limit "$CONTAINER_PIDS" \
  --tmpfs /tmp:rw,noexec,nosuid,size=64m \
  -e HOME=/workspace \
  "${VOLS[@]}" \
  -w /workspace \
  "$IMAGE" sleep infinity >/dev/null
docker start "$WS" >/dev/null
echo "[1/7] container '$WS' running (network=none, ro-rootfs, no-caps, 256m/1cpu/64pids)"

# -----------------------------------------------------------------------------
# 2. ACT tier: grant hermes rw on config dirs via ACLs (app ownership kept)
# -----------------------------------------------------------------------------
if (( ACT_TIER )); then
  for d in "${CONFIG_DIR_ARRAY[@]}"; do
    setfacl -R -m "u:$HERMES_UID:rwX" "$d"     # rw now ...
    setfacl -R -d -m "u:$HERMES_UID:rwX" "$d"  # ... and on files the app recreates
  done
  echo "[2/7] ACLs granted on ${CONFIG_DIR_ARRAY[*]}"
else
  echo "[2/7] MONITOR tier - no rw config dirs"
fi
for d in "${RO_DIR_ARRAY[@]}"; do
  setfacl -R -m "u:$HERMES_UID:rX" "$d"       # read+list now ...
  setfacl -R -d -m "u:$HERMES_UID:rX" "$d"    # ... and on rotated/recreated files
done
if (( ${#RO_DIR_ARRAY[@]} )); then
  echo "      ro-ACLs granted on ${RO_DIR_ARRAY[*]}"
fi

# -----------------------------------------------------------------------------
# 3. Wrapper + sudoers (single source of truth, byte-identical docker argv)
# -----------------------------------------------------------------------------
TMP="$(mktemp)"
{
  echo '#!/bin/bash'
  echo '# Autogenerated by hermes_access_setup.sh - ForceCommand target for the hermes SSH account.'
  echo '# Sandboxed branch: any command string runs JAILED inside '"$WS"' as uid '"$HERMES_UID"'.'
  echo '# Do NOT "tighten" this branch into host-side exec - the jail IS the confinement.'
  echo 'if [ -n "$SSH_ORIGINAL_COMMAND" ]; then'
  echo '  case "$SSH_ORIGINAL_COMMAND" in'
  if (( ACT_TIER )); then
    for c in "${RESTART_CONTAINERS[@]}"; do
      echo "    \"docker restart $c\") exec sudo -n $DOCKER_BIN restart $c ;;"
    done
  fi
  for c in "${DIAG_CMDS[@]}"; do
    echo "    \"$c\") exec sudo -n $c ;;"
  done
  echo '    *) exec sudo -n '"$DOCKER_BIN"' exec --user '"$HERMES_UID:$HERMES_GID"' --workdir /workspace '"$WS"' /bin/sh -c "$SSH_ORIGINAL_COMMAND" ;;'
  echo '  esac'
  echo 'else'
  echo '  exec sudo -n '"$DOCKER_BIN"' exec -it --user '"$HERMES_UID:$HERMES_GID"' --workdir /workspace '"$WS"' /bin/bash'
  echo 'fi'
} > "$TMP"
install -m 755 "$TMP" "$WRAPPER"; rm -f "$TMP"   # owner=root: enforced by the EUID gate

TMP="$(mktemp)"
{
  echo "Defaults:hermes !requiretty"
  # NOTE: sudoers requires ':' inside command args to be escaped ('\:') - sudo
  # strips the backslash at parse time, so the MATCH stays identical to the
  # wrapper's literal argv. The wrapper itself uses the unescaped form.
  echo 'hermes ALL=(root) NOPASSWD: '"$DOCKER_BIN"' exec --user '"$HERMES_UID"'\:'"$HERMES_GID"' --workdir /workspace '"$WS"' /bin/sh -c *'
  echo 'hermes ALL=(root) NOPASSWD: '"$DOCKER_BIN"' exec -it --user '"$HERMES_UID"'\:'"$HERMES_GID"' --workdir /workspace '"$WS"' /bin/bash'
  if (( ACT_TIER )); then
    for c in "${RESTART_CONTAINERS[@]}"; do
      echo "hermes ALL=(root) NOPASSWD: $DOCKER_BIN restart $c"
    done
  fi
  for c in "${DIAG_CMDS[@]}"; do
    echo "hermes ALL=(root) NOPASSWD: $c"
  done
} > "$TMP"
if ! visudo -cf "$TMP" >/dev/null; then
  rm -f "$TMP"
  echo "ABORT: generated sudoers failed visudo -cf - nothing installed"; exit 1
fi
install -m 440 "$TMP" "$SUDOERS_FILE"; rm -f "$TMP"   # sudo requires root:root 440 - guaranteed by the EUID gate
echo "[3/7] wrapper + sudoers installed (docker argv byte-identical)"

# -----------------------------------------------------------------------------
# 4. sshd drop-in (Match all terminator!) + Include sanity + validate + reload
# -----------------------------------------------------------------------------
# sshd needs its privilege-separation dir at validation time. On socket-
# activated hosts (ssh.socket) it does not exist until first use, which makes
# bare `sshd -t/-T` fail with "Missing privilege separation directory".
# Debian's own ssh.service ships the same ExecStartPre mkdir.
mkdir -p "$SSHD_DROPIN_DIR"
mkdir -p /run/sshd
if ! grep -Eq "^[[:space:]]*Include[[:space:]]+$SSHD_DROPIN_DIR/\*\.conf" "$SSHD_MAIN"; then
  echo "NOTE: $SSHD_MAIN lacks the drop-in Include line - adding it"
  FIRST_MATCH_LINE="$(grep -nE '^[[:space:]]*Match\b' "$SSHD_MAIN" | head -1 | cut -d: -f1 || true)"
  if [[ -n "${FIRST_MATCH_LINE:-}" ]]; then
    # insert BEFORE the first Match block so the drop-in parses in global context
    sed -i "${FIRST_MATCH_LINE}i Include $SSHD_DROPIN_DIR/*.conf" "$SSHD_MAIN"
  else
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
  # Terminate the block. On modern OpenSSH (verified 10.0p2/Debian 13) an
  # included file's EOF already ends the Match context, but older sshd
  # parses everything after the Include (Subsystem sftp, UsePAM...) INSIDE
  # "Match User hermes" - breaking SFTP for every other user. One line,
  # version-proof. The post-deploy self-check asserts both directions.
  echo 'Match all'
} > "$TMP"
install -m 644 "$TMP" "$SSHD_DROPIN"; rm -f "$TMP"

if ! $SSH -t -f "$SSHD_MAIN"; then
  rm -f "$SSHD_DROPIN"
  echo "ABORT: sshd -t failed with the generated drop-in - removed it, daemon NOT reloaded"; exit 1
fi
# Reload while the account does not exist yet: a Match block for a missing user
# is inert, so a reload failure aborts/warns BEFORE any credential exists. If
# the reload genuinely fails, the key-level command= backstop still confines.
if ! systemctl reload ssh 2>/dev/null && ! systemctl reload sshd 2>/dev/null; then
  echo "WARN: sshd reload failed - config is validated and on disk; reload manually (or it is socket-activated and applies on next connection)"
fi
echo "[4/7] sshd drop-in active (Match block terminated with 'Match all')"

# -----------------------------------------------------------------------------
# 5. Account + authorized_keys - LAST, so nothing can log in before this point
# -----------------------------------------------------------------------------
getent group hermes >/dev/null || groupadd -g "$HERMES_GID" hermes
id hermes >/dev/null 2>&1 || \
  useradd -u "$HERMES_UID" -g "$HERMES_GID" -d "$HERMES_ACCESS_HOME" -s /bin/bash -M hermes
mkdir -p "$HERMES_ACCESS_HOME/.ssh"
printf '%s %s\n' "command=\"$WRAPPER\",$KEY_OPTS" "$HERMES_PUBKEY" \
  > "$HERMES_ACCESS_HOME/.ssh/authorized_keys"
chmod 700 "$HERMES_ACCESS_HOME/.ssh"; chmod 600 "$HERMES_ACCESS_HOME/.ssh/authorized_keys"
chown -R "$HERMES_UID:$HERMES_GID" "$HERMES_ACCESS_HOME"; chmod 750 "$HERMES_ACCESS_HOME"
echo "[5/7] account 'hermes' ready - key carries its own command= backstop"

# -----------------------------------------------------------------------------
# 6. Deploy manifest (verify/rollback source this - never edit by hand)
# -----------------------------------------------------------------------------
{
  echo "# Generated by hermes_access_setup.sh - sourced by hermes_verify.sh / hermes_rollback.sh"
  echo "HERMES_UID=$HERMES_UID"
  echo "HERMES_GID=$HERMES_GID"
  echo "HERMES_ACCESS_HOME=$HERMES_ACCESS_HOME"
  echo "WS=$WS"
  echo "WRAPPER=$WRAPPER"
  echo "SUDOERS_FILE=$SUDOERS_FILE"
  echo "SSHD_DROPIN=$SSHD_DROPIN"
  echo "SSHD_MAIN=$SSHD_MAIN"
  echo "ACT_TIER=$ACT_TIER"
  echo "CONTAINER_MEMORY=$CONTAINER_MEMORY"
  echo "CONTAINER_CPUS=$CONTAINER_CPUS"
  echo "CONTAINER_PIDS=$CONTAINER_PIDS"
  echo "RESTART_ALLOW=\"$RESTART_ALLOW\""
  echo "CONFIG_DIRS=\"$CONFIG_DIRS\""
  echo "DIAG_ALLOW=\"$DIAG_ALLOW\""
  echo "DOCKER_READ=\"${DOCKER_READ:-}\""
  echo "DOCKER_LOGS=\"${DOCKER_LOGS:-}\""
  echo "DOCKER_LOG_TAIL=\"${_DLOG_TAIL:-}\""
  echo "RO_DIRS=\"$RO_DIRS\""
  echo "DEPLOYED_AT=$(date -Is)"
} > "$MANIFEST"
chmod 600 "$MANIFEST"
echo "[6/7] manifest written: $MANIFEST"

# -----------------------------------------------------------------------------
# 7. Post-deploy self-check - prove the jail is live before calling it done
# NOTE: capture-then-grep, NEVER `sshd -T | grep -q` - under `set -o pipefail`
# grep -q's early exit SIGPIPEs sshd (rc 141) and the pipeline reads as FAILED
# even when the match succeeded. Found the hard way on a real OpenSSH 9.2 box.
# /run/sshd is re-ensured here: on socket-activated hosts systemd can remove
# the RuntimeDirectory between our step-4 validation and this check.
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
    echo "FAIL: wrapper sanity check (sudoers -> docker exec) did not run"; exit 1; }
  if [[ "$OUT" != "$HERMES_UID" ]]; then
    echo "FAIL: wrapper ran as '${OUT:-<empty>}', expected $HERMES_UID"; exit 1
  fi
  if runuser -u hermes -- env SSH_ORIGINAL_COMMAND='docker restart hermes-nonallowed' "$WRAPPER" >/dev/null 2>&1; then
    echo "FAIL: unlisted 'docker restart' unexpectedly succeeded"; exit 1
  fi
  if (( ${#DIAG_CMDS[@]} )); then
    runuser -u hermes -- env SSH_ORIGINAL_COMMAND="${DIAG_CMDS[0]}" "$WRAPPER" >/dev/null 2>&1 || { echo "FAIL: first DIAG command did not run: ${DIAG_CMDS[0]}"; exit 1; }
    if runuser -u hermes -- env SSH_ORIGINAL_COMMAND="x-mutated ${DIAG_CMDS[0]}" "$WRAPPER" >/dev/null 2>&1; then
      echo "FAIL: mutated DIAG argv unexpectedly reached the host (sudoers too broad?)"; exit 1
    fi
  fi
else
  echo "WARN: runuser unavailable - skipped wrapper sanity check (run hermes_verify.sh)"
fi
echo "[7/7] self-check passed: ForceCommand active, global config intact, wrapper jailed"
echo
echo "DONE. Next: bash hermes_verify.sh   (read-only health check; rollback is hermes_rollback.sh)"
echo "And from a DIFFERENT host, the ssh tests printed at the end of the verify output."
