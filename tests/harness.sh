#!/usr/bin/env bash
# =============================================================================
# harness.sh v4 — end-to-end test for hermes-remote-access
#
# Run as:  unshare -Urm bash tests/harness.sh <scratch-dir>
#
# unshare -Urm gives a fake-root user + mount namespace so the scripts' EUID
# gates pass and we can mount a private tmpfs over /run/sshd (the real one is
# owned by an unmapped uid, which makes sshd -t fail inside the namespace).
# Nothing outside <scratch-dir> (and the private mounts) is touched.
#
# Executes the REAL hermes_access_setup.sh, hermes_verify.sh, and
# all paths redirected, stub docker/sudo/runuser/useradd/setfacl/chown/
# systemctl/id, but REAL visudo and REAL sshd so the generated sudoers and
# sshd configs get genuinely parsed. The stub jail excludes docker from PATH
# (like the real container) so in-jail "docker ..." fails as in production.
#
# Verifies: generated artifacts, fail-closed ordering, validation aborts,
# rollback ordering (incl. docker-down), and a negative control for the sshd
# Match-block question on this box's real OpenSSH.
# =============================================================================
set -uo pipefail
PROJ="$(cd "$(dirname "$0")/.." && pwd)"
H="$1"
SSHD_BIN="$(command -v sshd || echo /usr/sbin/sshd)"
rm -rf "$H"; mkdir -p "$H"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok: $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL: $*"; }
tg()  { local n="$1" p="$2" f="$3"; if grep -qF "$p" "$f"; then ok "$n"; else bad "$n (missing: $p)"; fi; }
no()  { local n="$1" p="$2" f="$3"; if grep -qF "$p" "$f"; then bad "$n (found: $p)"; else ok "$n"; fi; }
run_setup() {
  # -C pins the cwd so relative paths in the harness are deterministic
  # regardless of where the harness is launched from.
  env -C "$H/home" -i PATH="$H/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HOME="$H/home" DOCKER_LOG="$H/docker.log" SUDOERS_FILE="$H/etc/sudoers.d/hermes" \
      HERMES_UID=3720 HERMES_GID=3720 HERMES_ACCESS_HOME="$H/srv/hermes" \
      HERMES_HOME="$H/poison" \
      WS=h-ws WRAPPER="$H/bin/hermes-shell" DOCKER_BIN="$H/bin/docker" \
      SUDOERS_FILE="$H/etc/sudoers.d/hermes" SSHD_DROPIN_DIR="$H/sshd_config.d" \
      SSHD_MAIN="$H/etc/sshd_config" MANIFEST="$H/etc/manifest.env" \
      HERMES_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeTestKeyNotARealKey harness" \
      "$@" \
      bash "$PROJ/scripts/linux/hermes_access_setup.sh"
}
run_verify() {
  env -i PATH="$H/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HOME="$H/home" MANIFEST="$H/etc/manifest.env" SUDOERS_FILE="$H/etc/sudoers.d/hermes" \
      HERMES_ACCESS_HOME="$H/srv/hermes" HERMES_HOME="$H/poison" WS=h-ws WRAPPER="$H/bin/hermes-shell" \
      SSHD_DROPIN="$H/sshd_config.d/hermes.conf" SSHD_MAIN="$H/etc/sshd_config" \
      bash "$PROJ/scripts/linux/hermes_verify.sh"
}
run_rollback() {
  env -i PATH="$H/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HOME="$H/home" MANIFEST="$H/etc/manifest.env" SUDOERS_FILE="$H/etc/sudoers.d/hermes" \
      HERMES_ACCESS_HOME="$H/srv/hermes" HERMES_HOME="$H/poison" WS=h-ws WRAPPER="$H/bin/hermes-shell" \
      SSHD_DROPIN="$H/sshd_config.d/hermes.conf" SSHD_MAIN="$H/etc/sshd_config" \
      bash "$PROJ/scripts/linux/hermes_rollback.sh" -y
}

# ---- scaffolding -------------------------------------------------------------
mkdir -p "$H/bin" "$H/jailbin" "$H/etc/sudoers.d" "$H/sshd_config.d" "$H/srv/hermes" "$H/home" "$H/appdata"
# private tmpfs over /run/sshd: sshd's privsep dir must be owned by (our fake)
# root with sane perms; the host's is owned by an unmapped uid.
if ! mount -t tmpfs -o mode=0755,uid=0,gid=0 none /run/sshd 2>/dev/null; then
  echo "WARN: could not tmpfs-mount /run/sshd - sshd checks may fail in-namespace"
fi
ssh-keygen -t ed25519 -N '' -f "$H/ssh_host_ed25519_key" -q
# Debian-style main sshd_config: Include FIRST, then global directives — the
# exact layout that motivated the 'Match all' fix.
printf 'Include %s/sshd_config.d/*.conf\nHostKey %s/ssh_host_ed25519_key\nSubsystem sftp internal-sftp\nUsePAM yes\nX11Forwarding yes\n' \
  "$H" "$H" > "$H/etc/sshd_config"

cat > "$H/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$DOCKER_LOG"
case "$1" in
  info) exit 0 ;;
  rm) exit 0 ;;
  create) echo "stub-container-id"; exit 0 ;;
  start|restart) exit 0 ;;
  exec)
    # emulate the jail: run the command with the stub dir stripped from PATH
    # so in-jail "docker ..." fails exactly like the real container.
    # Re-assemble `sh -c '<cmd>'` correctly: the command arrives as ONE argv.
    shift; while [[ "$1" != h-ws ]]; do shift; done; shift
    if [[ "$1" == sh || "$1" == /bin/sh ]] && [[ "$2" == -c ]]; then
      shift 2
      PATH="__JAILPATH__" HOME=/workspace eval "${SSH_ORIGINAL_COMMAND:-$1}"
    else
      exit 0   # interactive /bin/bash branch
    fi
    ;;
  inspect) exit 0 ;;
  ps)
    case "$2" in
      -a)
        if [[ "${3:-}" == --format ]]; then
          printf 'h-ws\n'   # the jail container itself
        fi
        ;;
      --format)
        # running-only list (used by DOCKER_LOGS=auto): jail is 'sleep infinity',
        # report it so the auto test has at least one running container
        printf 'h-ws\n'
        ;;
    esac
    exit 0 ;;
  stats|logs) exit 0 ;;
  *) exit 0 ;;
esac
EOF
sed -i "s|__JAILPATH__|$H/jailbin:/usr/bin:/bin|" "$H/bin/docker"
cat > "$H/bin/sudo" <<'EOF'
#!/usr/bin/env bash
# emulate the exact sudoers argv match against the generated sudoers file
if [ "${1:-}" = "-l" ]; then sed 's/^/    /' "$SUDOERS_FILE"; exit 0; fi
shift
ARGS="$*"
while IFS= read -r line; do
  case "$line" in hermes*NOPASSWD*) ;; *) continue ;; esac
  pat="${line#hermes ALL=(root) NOPASSWD: }"
  # real sudo unescapes '\:' at parse time; do the same so argv matches
  pat="${pat//\\:/:}"
  if [ "$(printf '%s' "$pat" | tail -c1)" = "*" ]; then
    pre="${pat%??}"      # strip trailing " *"
    case "$ARGS" in "$pre "*) exec "$@" ;; esac
  else
    case "$ARGS" in "$pat"|"$pat "*) exec "$@" ;; esac
  fi
done < "$SUDOERS_FILE"
echo "sudo: no matching allowlist entry for: $ARGS" >&2
exit 1
EOF
cat > "$H/bin/runuser" <<'EOF'
#!/usr/bin/env bash
while [[ "$1" != -- ]]; do shift; done; shift
exec env "$@"
EOF
for c in useradd userdel groupadd groupdel systemctl chown; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$H/bin/$c"
done
# getent stub: the REAL host has a 'hermes' group (gid 987, fleet accounts),
# which trips the setup script's pre-existing-group check and aborts the suite.
# Report hermes as absent, keep adm/systemd-journal present, delegate the rest.
cat > "$H/bin/getent" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "group hermes"|"passwd hermes") exit 2 ;;
  "group systemd-journal") echo "systemd-journal:x:999:"; exit 0 ;;
  "group adm") echo "adm:x:4:"; exit 0 ;;
  *) exec /usr/bin/getent "$@" ;;
esac
EOF
cat > "$H/bin/setfacl" <<EOF
#!/usr/bin/env bash
echo "setfacl \$*" >> "$H/stubs.log"
exit 0
EOF
# host-side id: the scripts probe for a 'hermes' account (stubbed as existing)
cat > "$H/bin/id" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  hermes) exit 0 ;;
  "-u hermes") echo 3720; exit 0 ;;
  *) exec /usr/bin/id "$@" ;;
esac
EOF
# jail-side id: the wrapper's jailed `id -u` must report the confined uid
printf '#!/usr/bin/env bash\nif [[ "${1:-}" == "-u" ]]; then echo 3720; else /usr/bin/id "$@"; fi\n' > "$H/jailbin/id"
chmod +x "$H/bin"/* "$H/jailbin"/*
export SUDOERS_FILE="$H/etc/sudoers.d/hermes" STUBS_LOG="$H/stubs.log" DOCKER_LOG="$H/docker.log"
export PATH="$H/bin:$PATH"
touch "$H/stubs.log"

# ================= RUN 1: MONITOR happy path =================================
echo "== RUN 1: MONITOR tier =="
OUT="$(run_setup 2>&1)"; RC=$?
[[ $RC -eq 0 ]] && ok "setup exit 0" || { bad "setup exit $RC"; echo "$OUT" | sed 's/^/  | /'; }
echo "$OUT" | tail -5 | sed 's/^/  | /'
tg "authorized_keys: command= backstop" 'command="' "$H/srv/hermes/.ssh/authorized_keys"
tg "authorized_keys: key options present" 'no-port-forwarding,no-agent-forwarding' "$H/srv/hermes/.ssh/authorized_keys"
tg "wrapper: jailed sh -c branch" 'sh -c "$SSH_ORIGINAL_COMMAND"' "$H/bin/hermes-shell"
tg "wrapper: pinned docker path" "$H/bin/docker" "$H/bin/hermes-shell"
tg "sudoers: exact exec argv grant" "NOPASSWD: $H/bin/docker exec --user 3720\:3720 --workdir /workspace h-ws /bin/sh -c *" "$H/etc/sudoers.d/hermes"
no  "sudoers: no restart grants (MONITOR)" 'docker restart' "$H/etc/sudoers.d/hermes"
tg "sshd drop-in: Match all terminator" 'Match all' "$H/sshd_config.d/hermes.conf"
tg "drop-in: ForceCommand points at wrapper" "ForceCommand $H/bin/hermes-shell" "$H/sshd_config.d/hermes.conf"
tg "manifest: ACT_TIER recorded" 'ACT_TIER=0' "$H/etc/manifest.env"
tg "manifest: SUDOERS_FILE recorded" "SUDOERS_FILE=$H/etc/sudoers.d/hermes" "$H/etc/manifest.env"
tg "manifest: SSHD_MAIN recorded" "SSHD_MAIN=$H/etc/sshd_config" "$H/etc/manifest.env"
tg "manifest: HERMES_ACCESS_HOME recorded" "HERMES_ACCESS_HOME=$H/srv/hermes" "$H/etc/manifest.env"
[[ ! -e "$H/poison" ]] && ok "ambient HERMES_HOME ignored (no poison dir)" || bad "ambient HERMES_HOME used as target home"
"$SSHD_BIN" -t -f "$H/etc/sshd_config" 2>/dev/null && ok "real sshd -t accepts merged config" || bad "real sshd -t rejects merged config"
JOUT="$(SSH_ORIGINAL_COMMAND='id -u' "$H/bin/hermes-shell" 2>&1)"; RC=$?
[[ $RC -eq 0 && "$JOUT" == "3720" ]] && ok "wrapper->sudo->docker chain returns jailed uid 3720" || bad "wrapper chain: rc=$RC out='$JOUT'"
DENY="$("$H/bin/sudo" -n "$H/bin/docker" restart not-allowed 2>&1)"; RC=$?
[[ $RC -ne 0 ]] && ok "unlisted restart rejected by sudoers emulator" || bad "unlisted restart ALLOWED"
no "host docker never receives unlisted restart" 'restart not-allowed' "$H/docker.log"

# ================= RUN 2: ACT tier ============================================
echo "== RUN 2: ACT tier =="
mkdir -p "$H/appdata/app1" "$H/appdata/app2"
echo "sekrit" > "$H/appdata/app1/token.env"; chmod 600 "$H/appdata/app1/token.env"
AOUT="$(run_setup ACT_TIER=1 RESTART_ALLOW="app1 app2" CONFIG_DIRS="$H/appdata/app1 $H/appdata/app2" 2>&1)"; ARC=$?
[[ $ARC -eq 0 ]] && ok "ACT setup exit 0" || { bad "ACT setup exit $ARC"; echo "$AOUT" | sed 's/^/  | /'; }
echo "$AOUT" | tail -4 | sed 's/^/  | /'
tg "sudoers: app1 restart grant" "NOPASSWD: $H/bin/docker restart app1" "$H/etc/sudoers.d/hermes"
tg "sudoers: app2 restart grant" "NOPASSWD: $H/bin/docker restart app2" "$H/etc/sudoers.d/hermes"
tg "wrapper: app1 case branch" '"docker restart app1")' "$H/bin/hermes-shell"
grep -q -- '--network none' "$H/docker.log" && ok "docker create: --network none" || bad "docker create: --network none"
grep -q -- '--memory 256m' "$H/docker.log" && ok "docker create: --memory 256m" || bad "docker create: --memory"
grep -q -- '--pids-limit 64' "$H/docker.log" && ok "docker create: --pids-limit 64" || bad "docker create: --pids-limit"
grep -q -- '--group-add' "$H/docker.log" && ok "docker create: --group-add (log groups)" || bad "docker create: --group-add"
grep -q -- '-e HOME=/workspace' "$H/docker.log" && ok "docker create: HOME=/workspace" || bad "docker create: HOME"
grep -q -- '--user 3720:3720' "$H/docker.log" && ok "docker create: confined uid" || bad "docker create: uid"
grep -q -- '--cap-drop ALL' "$H/docker.log" && ok "docker create: cap-drop ALL" || bad "docker create: cap-drop"
grep -q -- '--read-only' "$H/docker.log" && ok "docker create: read-only" || bad "docker create: read-only"
grep -q -- '--security-opt no-new-privileges' "$H/docker.log" && ok "docker create: no-new-privileges" || bad "docker create: nnp"
grep -q -- '--tmpfs /tmp:rw,noexec,nosuid,size=64m' "$H/docker.log" && ok "docker create: tmpfs noexec" || bad "docker create: tmpfs"
grep -q -- '/var/log:/var/log:ro' "$H/docker.log" && ok "docker create: /var/log ro" || bad "docker create: /var/log"
grep -q -- ":/configs/app1:rw" "$H/docker.log" && ok "docker create: unique /configs/app1 mount" || bad "docker create: /configs mount"
[[ "$(stat -c %a "$H/appdata/app1/token.env")" == "600" ]] \
  && ok "app secret stays mode 600 (no chmod 644)" || bad "app secret mode now $(stat -c %a "$H/appdata/app1/token.env")"
grep -q "setfacl -R -m u:3720:rwX" "$H/stubs.log" && ok "setfacl invoked for config dirs" || bad "setfacl not invoked"
grep -q "setfacl -R -d -m u:3720:rwX" "$H/stubs.log" && ok "setfacl default-ACL (app-recreated files covered)" || bad "default ACL not set"
RLIST="$("$H/bin/sudo" -n "$H/bin/docker" restart app1 2>&1)"; RC=$?
[[ $RC -eq 0 ]] && ok "listed restart (app1) allowed through sudoers emulator" || bad "listed restart rejected: $RLIST"
grep -q "docker restart app1" "$H/docker.log" && ok "restart reached stub docker" || bad "restart did not reach docker"

# ================= RUN 2b: DIAG + RO_DIRS + SMART/MD ==========================
echo "== RUN 2b: DIAG_ALLOW + RO_DIRS + SMART/MD =="
mkdir -p "$H/rodata/a/Logs" "$H/rodata/b/logs" "$H/rodata/c/My Logs"
echo x > "$H/rodata/a/Logs/server.log"
printf '#!/usr/bin/env bash\ncase "$*" in "-x 1 3") exit 0 ;; *) exit 1 ;; esac\n' > "$H/bin/iostat"
chmod +x "$H/bin/iostat"
DBOUT="$(run_setup DIAG_ALLOW="$H/bin/iostat -x 1 3" RO_DIRS="$H/rodata/a/Logs|$H/rodata/b/logs|$H/rodata/c/My Logs" 2>&1)"; DBRC=$?
[[ $DBRC -eq 0 ]] && ok "DIAG+RO setup exit 0" || { bad "DIAG+RO setup exit $DBRC"; echo "$DBOUT" | sed 's/^/  | /'; }
echo "$DBOUT" | tail -3 | sed 's/^/  | /'
tg "sudoers: exact diag grant" "NOPASSWD: $H/bin/iostat -x 1 3" "$H/etc/sudoers.d/hermes"
no  "sudoers: diag grants carry no wildcard" "NOPASSWD: $H/bin/iostat -x 1 3 *" "$H/etc/sudoers.d/hermes"
tg "wrapper: diag case branch" "\"$H/bin/iostat -x 1 3\") exec sudo -n $H/bin/iostat -x 1 3 ;;" "$H/bin/hermes-shell"
grep -q -- ":/rologs/Logs:ro" "$H/docker.log" && ok "docker create: /rologs/Logs :ro" || bad "docker create: rologs Logs bind"
grep -q -- ":/rologs/logs:ro" "$H/docker.log" && ok "docker create: /rologs/logs :ro" || bad "docker create: rologs logs bind"
grep -q -- ":/rologs/My Logs:ro" "$H/docker.log" && ok "docker create: space-containing RO dir mounts" || bad "docker create: spaced RO dir bind"
grep -q -- "setfacl -R -m u:3720:rX" "$H/stubs.log" && ok "setfacl rX granted (RO_DIRS)" || bad "setfacl rX missing"
grep -q -- "setfacl -R -d -m u:3720:rX" "$H/stubs.log" && ok "setfacl default rX (rotation-proof)" || bad "setfacl default rX missing"
DRC1=0; SSH_ORIGINAL_COMMAND="$H/bin/iostat -x 1 3" "$H/bin/hermes-shell" >/dev/null 2>&1 || DRC1=$?
[[ $DRC1 -eq 0 ]] && ok "diag exact argv through wrapper->sudo chain" || bad "diag positive rc=$DRC1"
DRC2=0; SSH_ORIGINAL_COMMAND="x-mutated $H/bin/iostat -x 1 3" "$H/bin/hermes-shell" >/dev/null 2>&1 || DRC2=$?
[[ $DRC2 -ne 0 ]] && ok "diag mutated argv rejected (falls to jailed branch)" || bad "diag mutated argv reached host"
drej() { local n="$1"; shift; if run_setup "$@" >/dev/null 2>&1; then bad "$n (accepted!)"; else ok "$n"; fi; }
drej "diag with shell metachar rejected" DIAG_ALLOW="/usr/bin/iostat -x 1 3; rm -rf /"
drej "diag non-allowlisted first token rejected" DIAG_ALLOW="/usr/bin/tee /etc/pwned"
drej "diag relative path rejected" DIAG_ALLOW="iostat -x 1 3"
drej "diag leading-space entry rejected" DIAG_ALLOW=" /usr/bin/iostat -x 1 3"
drej "RO_DIRS nonexistent rejected" RO_DIRS="$H/rodata/nope"
drej "RO_DIRS duplicate basename rejected" RO_DIRS="$H/rodata/a/Logs|$H/rodata/b/Logs"
# stub smartctl starts NON-executable, so command -v cannot find it:
# makes the "smartctl missing" rejection deterministic on any test host.
printf '#!/usr/bin/env bash\ncase "$1" in\n  --scan-open) { echo "__SCANDEV__ -d ata -a # stub"; echo "/dev/nvme0 -d nvme # stub"; }; exit 0 ;;\n  *) exit 0 ;;\nesac\n' > "$H/bin/smartctl"
drej "SMART_DEVS=auto with smartctl unavailable rejected" SMART_DEVS=auto
chmod +x "$H/bin/smartctl"
drej "SMART scan yielding no block devices rejected" SMART_DEVS=auto
drej "smartctl not bypassable via DIAG_ALLOW" DIAG_ALLOW="$H/bin/smartctl -x /dev/nx9"
DBDEV=""
for d in /dev/vda /dev/sda /dev/vdb /dev/nvme0n1 /dev/nvme1n1; do
  [[ -b $d ]] && { DBDEV=$d; break; }
done
if [[ -z "$DBDEV" ]]; then
  echo "  note: no block device visible to the test - SMART happy path skipped"
else
  sed -i "s|__SCANDEV__|$DBDEV|" "$H/bin/smartctl"
  SOUT="$(run_setup DIAG_ALLOW="$H/bin/iostat -x 1 3" RO_DIRS="$H/rodata/a/Logs" SMART_DEVS=auto 2>&1)"; SRC=$?
  [[ $SRC -eq 0 ]] && ok "SMART auto-scan build exit 0" || { bad "SMART build exit $SRC"; echo "$SOUT" | sed 's/^/  | /'; }
  tg "sudoers: smartctl per-device grant" "NOPASSWD: $H/bin/smartctl -x $DBDEV" "$H/etc/sudoers.d/hermes"
  tg "sudoers: smartctl scan grant" "NOPASSWD: $H/bin/smartctl --scan-open" "$H/etc/sudoers.d/hermes"
  tg "wrapper: smartctl case branch" "\"$H/bin/smartctl -x $DBDEV\") exec sudo -n $H/bin/smartctl -x $DBDEV ;;" "$H/bin/hermes-shell"
  tg "manifest: DIAG_ALLOW union includes smartctl" "smartctl -x $DBDEV" "$H/etc/manifest.env"
  BADSMART=""
  while read -r _sdev; do
    [[ -b "$_sdev" ]] || BADSMART="$_sdev"
  done < <(grep -oE "smartctl -x (/dev/[A-Za-z0-9]+)" "$H/etc/sudoers.d/hermes" | awk '{print $3}')
  [[ -z "$BADSMART" ]] && ok "every deployed smartctl target is a block device" || bad "non-block smartctl target deployed: $BADSMART"
  if grep -qE "smartctl -x /dev/nvme[0-9]+n[0-9]+p" "$H/etc/sudoers.d/hermes"; then
    bad "smartctl target is an NVMe PARTITION (redundant with parent disk)"
  else
    ok "no NVMe partition targets in the smartctl allowlist"
  fi
  SPOS=0; SSH_ORIGINAL_COMMAND="$H/bin/smartctl --scan-open" "$H/bin/hermes-shell" >/dev/null 2>&1 || SPOS=$?
  [[ $SPOS -eq 0 ]] && ok "smartctl scan-open through wrapper chain" || bad "smartctl scan rc=$SPOS"
  if command -v mdadm >/dev/null 2>&1; then
    echo "  note: mdadm present on test host - mdadm-missing reject skipped"
  else
    drej "MD_DEVS=auto without mdadm rejected" MD_DEVS=auto
  fi
  drej "MD_DEVS nonexistent array rejected" MD_DEVS="/dev/md9"
  drej "MD_DEVS non-md device rejected" MD_DEVS="$DBDEV"
fi

# ================= RUN 2c: DOCKER_READ / DOCKER_LOGS ==========================
echo "== RUN 2c: docker read-only visibility =="
DROUT="$(run_setup DOCKER_READ=1 DOCKER_LOGS=auto 2>&1)"; DRRC=$?
[[ $DRRC -eq 0 ]] && ok "DOCKER_READ+auto setup exit 0" || { bad "docker setup exit $DRRC"; echo "$DROUT" | sed 's/^/  | /'; }
tg "sudoers: docker ps -a grant"       "NOPASSWD: $H/bin/docker ps -a"                      "$H/etc/sudoers.d/hermes"
tg "sudoers: docker stats grant"       "NOPASSWD: $H/bin/docker stats --no-stream"          "$H/etc/sudoers.d/hermes"
tg "sudoers: docker logs grant (auto)" "NOPASSWD: $H/bin/docker logs --tail 200 --timestamps h-ws" "$H/etc/sudoers.d/hermes"
tg "wrapper: docker ps case branch"    "\"$H/bin/docker ps -a\") exec sudo -n $H/bin/docker ps -a ;;"  "$H/bin/hermes-shell"
tg "wrapper: docker logs case branch"  "\"$H/bin/docker logs --tail 200 --timestamps h-ws\") exec sudo -n $H/bin/docker logs --tail 200 --timestamps h-ws ;;" "$H/bin/hermes-shell"
tg "manifest: DOCKER_READ recorded"    'DOCKER_READ="1"'                                   "$H/etc/manifest.env"
tg "manifest: DOCKER_LOGS recorded"    'DOCKER_LOGS="auto"'                                "$H/etc/manifest.env"
no  "sudoers: no docker inspect grant"         "NOPASSWD: $H/bin/docker inspect"           "$H/etc/sudoers.d/hermes"
no  "sudoers: no docker run grant"             "NOPASSWD: $H/bin/docker run"               "$H/etc/sudoers.d/hermes"
DP1=0; SSH_ORIGINAL_COMMAND="$H/bin/docker ps -a" "$H/bin/hermes-shell" >/dev/null 2>&1 || DP1=$?
[[ $DP1 -eq 0 ]] && ok "docker ps -a exact argv through wrapper->sudo chain" || bad "docker ps rc=$DP1"
DP2=0; SSH_ORIGINAL_COMMAND="$H/bin/docker logs --tail 200 --timestamps h-ws" "$H/bin/hermes-shell" >/dev/null 2>&1 || DP2=$?
[[ $DP2 -eq 0 ]] && ok "docker logs exact argv through wrapper->sudo chain" || bad "docker logs rc=$DP2"
# negatives use RELATIVE paths (convention from the restart-deny test): any
# string that fails the exact case match falls to the jailed branch, where a
# relative 'docker' is absent from the emulated jail PATH -> nonzero.
DP3=0; SSH_ORIGINAL_COMMAND="docker logs --tail 999 --timestamps h-ws" "$H/bin/hermes-shell" >/dev/null 2>&1 || DP3=$?
[[ $DP3 -ne 0 ]] && ok "mutated docker logs argv falls to jailed branch" || bad "mutated argv reached host"
DP4=0; SSH_ORIGINAL_COMMAND="docker inspect h-ws" "$H/bin/hermes-shell" >/dev/null 2>&1 || DP4=$?
[[ $DP4 -ne 0 ]] && ok "docker inspect not grantable (falls to jailed branch)" || bad "inspect reached host"
DP5=0; SSH_ORIGINAL_COMMAND="docker logs --tail 200 --timestamps h-ws; touch /tmp/pwn" "$H/bin/hermes-shell" >/dev/null 2>&1 || DP5=$?
# rc here is the JAIL's (the appended payload may succeed inside the jail, which
# is the point of confinement) - so assert on the boundary instead: the mutated
# string must NEVER have reached the HOST docker CLI as a logs invocation.
# (The jailed branch shows up in the stub log as 'docker exec ...', harmless.)
if grep -qE '^docker logs --tail 200 --timestamps h-ws;' "$H/docker.log"; then
  bad "mutated docker logs string reached HOST docker CLI"
else
  ok "mutated docker logs string never reached host CLI (jailed branch took it)"
fi
grep -q -- 'exec --user 3720:3720 --workdir /workspace h-ws /bin/sh -c docker logs' "$H/docker.log" \
  && ok "payload verifiably executed inside the jail, not on the host" \
  || bad "payload neither matched a host grant nor reached the jail exec branch"
drej "docker not bypassable via DIAG_ALLOW" DIAG_ALLOW="$H/bin/docker ps -a"
drej "DOCKER_LOGS phantom container rejected" DOCKER_LOGS="no-such-container"
drej "DOCKER_READ bad value rejected" DOCKER_READ=sure
drej "DOCKER_LOG_TAIL non-numeric rejected" DOCKER_LOGS=auto DOCKER_LOG_TAIL=lots
DEOUT="$(run_setup DOCKER_READ=1 DOCKER_LOGS="h-ws" 2>&1)"; DERC=$?
[[ $DERC -eq 0 ]] && ok "DOCKER_LOGS explicit-list build exit 0" || { bad "explicit-list build exit $DERC"; echo "$DEOUT" | sed 's/^/  | /'; }
drej "DOCKER_LOGS explicit phantom rejected" DOCKER_LOGS="h-ws no-such-container"
echo "$DROUT" | tail -3 | sed 's/^/  | /'

# ================= RUN 3: validation aborts ==================================
echo "== RUN 3: validation aborts =="
t_reject() { local n="$1"; shift; if run_setup "$@" >/dev/null 2>&1; then bad "$n (accepted!)"; else ok "$n"; fi; }
t_reject "ACT_TIER=yes rejected" ACT_TIER=yes
t_reject "ACT_TIER=9 rejected" ACT_TIER=9
t_reject "bad container name rejected" ACT_TIER=1 RESTART_ALLOW="app1;rm -rf /"
t_reject "relative CONFIG_DIRS rejected" ACT_TIER=1 CONFIG_DIRS="appdata/app1"
t_reject "placeholder CONFIG_DIRS rejected" ACT_TIER=1 CONFIG_DIRS="/srv/appdata/app1/config"
t_reject "nonexistent CONFIG_DIRS rejected" ACT_TIER=1 CONFIG_DIRS="$H/appdata/nope"
t_reject "duplicate basenames rejected" ACT_TIER=1 CONFIG_DIRS="$H/appdata/app1 $H/appdata/x/app1"
t_reject "missing pubkey rejected" HERMES_PUBKEY=""
t_reject "invalid pubkey rejected" HERMES_PUBKEY="not-a-key"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAnotherFakeKeyForFallbackTest x\n' > "$H/home/hermes.pub"
t_reject "missing pubkey rejected even with ./hermes.pub" HERMES_PUBKEY=""
rm -f "$H/home/hermes.pub"
# Shared pubkey validator: accepts all supported OpenSSH/FIDO key types, rejects junk.
# shellcheck source=hermes_pubkey_lib.sh disable=SC1091
. "$PROJ/scripts/linux/hermes_pubkey_lib.sh"
vok() { local n="$1" k="$2"; if validate_hermes_pubkey "$k" >/dev/null 2>&1; then ok "$n"; else bad "$n"; fi; }
vno() { local n="$1" k="$2"; if validate_hermes_pubkey "$k" >/dev/null 2>&1; then bad "$n (accepted)"; else ok "$n"; fi; }
vok "pubkey validator: ssh-ed25519" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeTestKeyNotARealKey harness"
vok "pubkey validator: ecdsa-sha2-nistp384" "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAI fake"
vok "pubkey validator: sk-ssh-ed25519@openssh.com" "sk-ssh-ed25519@openssh.com AAAAC3NzaC1lZDI1NTE5AAAAIFakeTestKeyNotARealKey fido"
vok "pubkey validator: sk-ecdsa-sha2-nistp256@openssh.com" "sk-ecdsa-sha2-nistp256@openssh.com AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAI fido"
vno "pubkey validator: rejects ***@openssh.com" "***@openssh.com AAAAC3NzaC1lZDI1NTE5AAAAIFakeTestKeyNotARealKey"
vno "pubkey validator: rejects multi-line" $'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeTestKeyNotARealKey harness\nssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ fake'

# ================= RUN 4: verify script (stubs expected to fail some) ========
echo "== RUN 4: verify (mixed expected: stub inspect returns empty) =="
VOUT="$(run_verify 2>&1)"; VRC=$?
echo "$VOUT" | grep -E "^  (PASS|FAIL|WARN)" | head -32 | sed 's/^/  | /'
echo "  (verify exit=$VRC)"
echo "$VOUT" | grep -q "PASS: ForceCommand active for hermes" && ok "verify: ForceCommand PASSED (real sshd)" || bad "verify: ForceCommand check"
echo "$VOUT" | grep -q "PASS: global sshd config intact" && ok "verify: no Match leak (real sshd)" || bad "verify: leak check"
echo "$VOUT" | grep -q "PASS: drop-in terminated" && ok "verify: Match all terminator detected" || bad "verify: terminator check"
echo "$VOUT" | grep -q "PASS: sudoers.d/hermes valid" && ok "verify: real visudo validated generated sudoers" || bad "verify: visudo check"
echo "$VOUT" | grep -q "PASS: authorized_keys carries command= backstop" && ok "verify: key backstop detected" || bad "verify: backstop check"
echo "$VOUT" | grep -q "PASS: manifest present" && ok "verify: manifest detected" || bad "verify: manifest check"
echo "$VOUT" | grep -q "PASS: wrapper executes jailed" && ok "verify: boundary test (runuser->wrapper) PASSED" || bad "verify: boundary test"
echo "$VOUT" | grep -q "denied" && ok "verify: unlisted-restart deny observed" || bad "verify: deny test"
echo "$VOUT" | grep -q "sudoers allowlist for hermes:" && ok "verify: sudo -l allowlist shown" || bad "verify: allowlist display"
echo "$VOUT" | grep -q "PASS: DIAG exact-argv runs on host" && ok "verify: diag positive check" || bad "verify: diag positive check"
echo "$VOUT" | grep -q "PASS: DIAG mutated argv falls to jailed branch" && ok "verify: diag deny check" || bad "verify: diag deny check"

# ================= RUN 5: rollback ============================================
echo "== RUN 5: rollback =="
mkdir -p "$H/srv/hermes/.ssh"; echo "key" > "$H/srv/hermes/.ssh/authorized_keys"
ROUT="$(run_rollback 2>&1)"; RRC=$?
echo "$ROUT" | grep -E "ok:|FAILED|note:|INCOMPLETE|Rolled" | sed 's/^/  | /'
[[ ! -e "$H/srv/hermes/.ssh/authorized_keys" ]] && ok "rollback: credential removed" || bad "rollback: authorized_keys survives"
[[ ! -e "$H/etc/sudoers.d/hermes" ]] && ok "rollback: sudoers removed" || bad "rollback: sudoers survives"
[[ ! -e "$H/bin/hermes-shell" ]] && ok "rollback: wrapper removed" || bad "rollback: wrapper survives"
[[ ! -e "$H/sshd_config.d/hermes.conf" ]] && ok "rollback: drop-in removed" || bad "rollback: drop-in survives"
[[ ! -e "$H/etc/manifest.env" ]] && ok "rollback: manifest removed" || bad "rollback: manifest survives"
[[ -d "$H/srv/hermes/data" ]] && ok "rollback: workspace data kept" || bad "rollback: data destroyed"
[[ $RRC -eq 0 ]] && ok "rollback exit 0" || bad "rollback exit $RRC"

# ---- rollback ordering: docker broken ----------------------------------------
echo "== RUN 5b: rollback with docker down =="
mkdir -p "$H/srv/hermes/.ssh"; echo "key" > "$H/srv/hermes/.ssh/authorized_keys"
printf '#!/usr/bin/env bash\nexit 1\n' > "$H/bin/docker"; chmod +x "$H/bin/docker"
RO2="$(run_rollback 2>&1)"; RRC2=$?
echo "$RO2" | grep -E "authorized_keys|FAILED|INCOMPLETE|ok:" | sed 's/^/  | /'
[[ ! -e "$H/srv/hermes/.ssh/authorized_keys" ]] && ok "docker-down rollback: credential STILL removed first" || bad "docker-down: credential survives"
[[ $RRC2 -ne 0 ]] && ok "docker-down rollback exits nonzero (incomplete reported)" || bad "docker-down rollback claims clean exit"

# ================= RUN 6: negative control — real sshd Match semantics ========
SSHD_VER="$("$SSHD_BIN" --help 2>&1 | grep -o 'OpenSSH_[0-9.]*' | head -1)"
echo "== RUN 6: negative control (real $SSHD_BIN, $SSHD_VER) =="
# A) OLD bug: unterminated Match drop-in
printf 'Match User hermes\n    ForceCommand /bin/false\n' > "$H/sshd_config.d/hermes.conf"
LEAK_A="$("$SSHD_BIN" -T -C user=root,host=x,addr=127.0.0.1 -f "$H/etc/sshd_config" 2>&1 | grep -c '^subsystem sftp')"
# B) our fixed drop-in
printf 'Match User hermes\n    ForceCommand /bin/false\nMatch all\n' > "$H/sshd_config.d/hermes.conf"
LEAK_B="$("$SSHD_BIN" -T -C user=root,host=x,addr=127.0.0.1 -f "$H/etc/sshd_config" 2>&1 | grep -c '^subsystem sftp')"
echo "  unterminated Match -> root sees subsystem sftp: $LEAK_A (1=intact, 0=SFTP broken for all users)"
echo "  terminated Match all -> root sees subsystem sftp: $LEAK_B"
if [[ "$LEAK_A" == "0" && "$LEAK_B" == "1" ]]; then
  echo "  -> CONFIRMED: unterminated Match swallows the rest of the config on this sshd; our terminator prevents it"
  ok "negative control: terminator provably fixes a real leak on this box"
elif [[ "$LEAK_A" == "1" && "$LEAK_B" == "1" ]]; then
  echo "  -> this sshd ends Match at included-file EOF (modern behavior); terminator is version-proof hygiene"
  ok "negative control: no leak on this sshd version; terminator harmless"
else
  bad "negative control produced unexpected result (A=$LEAK_A B=$LEAK_B) - investigate"
fi
FC="$("$SSHD_BIN" -T -C user=hermes,host=x,addr=127.0.0.1 -f "$H/etc/sshd_config" 2>/dev/null | grep -c '^forcecommand /bin/false')"
[[ "$FC" == "1" ]] && ok "ForceCommand active for hermes (real sshd effective config)" || bad "ForceCommand missing for hermes ($FC)"
rm -f "$H/sshd_config.d/hermes.conf"

echo ""
echo "HARNESS v4 RESULT: pass=$PASS fail=$FAIL"
exit $(( FAIL > 0 ))
