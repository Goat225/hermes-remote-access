#!/usr/bin/env bash
# =============================================================================
# harness_nodocker.sh — end-to-end test for the NO-DOCKER access package
# (hermes_access_setup_nodocker.sh / hermes_verify_nodocker.sh /
#  hermes_rollback_nodocker.sh).
#
# Run as:  unshare -Urm bash tests/harness_nodocker.sh <scratch-dir>
#
# Same philosophy as harness.sh: fake-root user+mount namespace (unshare -Urm),
# stub sudo/runuser/useradd/... with REAL visudo and REAL sshd so generated
# sudoers + sshd configs get genuinely parsed, REAL restricted bash (rbash)
# exercising the real wrapper. Nothing outside <scratch-dir> is touched.
# Pin the cwd (env -C) so relative paths are deterministic.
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
  env -C "$H/home" -i PATH="$H/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HOME="$H/home" SUDOERS_FILE="$H/etc/sudoers.d/hermes" \
      HERMES_UID=3720 HERMES_GID=3720 HERMES_ACCESS_HOME="$H/srv/hermes" \
      HERMES_HOME="$H/poison" \
      BIN_DIR="$H/jailbin" WRAPPER="$H/bin/hermes-shell" \
      SSHD_DROPIN_DIR="$H/sshd_config.d" SSHD_MAIN="$H/etc/sshd_config" \
      MANIFEST="$H/etc/manifest.env" \
      HERMES_PUBKEY="${HERMES_PUBKEY_OVERRIDE-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeTestKeyNotARealKey harness}" \
      "$@" \
      bash "$PROJ/scripts/linux/hermes_access_setup_nodocker.sh"
}
run_verify() {
  env -i PATH="$H/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HOME="$H/home" MANIFEST="$H/etc/manifest.env" SUDOERS_FILE="$H/etc/sudoers.d/hermes" \
      HERMES_ACCESS_HOME="$H/srv/hermes" HERMES_HOME="$H/poison" BIN_DIR="$H/jailbin" WRAPPER="$H/bin/hermes-shell" \
      SSHD_DROPIN="$H/sshd_config.d/hermes.conf" SSHD_MAIN="$H/etc/sshd_config" \
      bash "$PROJ/scripts/linux/hermes_verify_nodocker.sh"
}
run_rollback() {
  env -i PATH="$H/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HOME="$H/home" MANIFEST="$H/etc/manifest.env" \
      HERMES_ACCESS_HOME="$H/srv/hermes" HERMES_HOME="$H/poison" BIN_DIR="$H/jailbin" WRAPPER="$H/bin/hermes-shell" \
      SSHD_DROPIN="$H/sshd_config.d/hermes.conf" SSHD_MAIN="$H/etc/sshd_config" \
      bash "$PROJ/scripts/linux/hermes_rollback_nodocker.sh" -y
}

# ---- scaffolding --------------------------------------------------------------
mkdir -p "$H/bin" "$H/jailbin" "$H/etc/sudoers.d" "$H/sshd_config.d" "$H/srv/hermes" "$H/home"
if ! mount -t tmpfs -o mode=0755,uid=0,gid=0 none /run/sshd 2>/dev/null; then
  echo "WARN: could not tmpfs-mount /run/sshd - sshd checks may fail in-namespace"
fi
ssh-keygen -t ed25519 -N '' -f "$H/ssh_host_ed25519_key" -q
printf 'Include %s/sshd_config.d/*.conf\nHostKey %s/ssh_host_ed25519_key\nSubsystem sftp internal-sftp\nUsePAM yes\nX11Forwarding yes\n' \
  "$H" "$H" > "$H/etc/sshd_config"

# stub sudo: emulate the exact sudoers argv match, then EXEC the real command
# (stub must exec "$@", not hardcode one binary — harness.sh lesson).
cat > "$H/bin/sudo" <<EOF
#!/bin/bash
if [ "\${1:-}" = "-l" ]; then sed 's/^/    /' "$H/etc/sudoers.d/hermes"; exit 0; fi
[ "\${1:-}" = "-n" ] && shift
ARGS="\$*"
while IFS= read -r line; do
  case "\$line" in hermes*NOPASSWD*) ;; *) continue ;; esac
  pat="\${line#hermes ALL=(root) NOPASSWD: }"
  pat="\${pat//\\\\:/:}"
  case "\$ARGS" in "\$pat"|"\$pat "*) exec "\$@" ;; esac
done < "$H/etc/sudoers.d/hermes"
echo "sudo: no matching allowlist entry for: \$ARGS" >&2
exit 1
EOF
cat > "$H/bin/runuser" <<'EOF'
#!/bin/bash
while [[ "$1" != -- ]]; do shift; done; shift
exec env "$@"
EOF
for c in useradd userdel groupadd groupdel usermod systemctl chown; do
  printf '#!/bin/bash\nexit 0\n' > "$H/bin/$c"
done
# getent stub: the REAL host /etc/group now contains a 'hermes' group
# (gid 987, a pre-existing host group). Without this stub the base script's
# pre-existing-group check aborts the whole suite. Report hermes as absent and
# keep systemd-journal present; delegate everything else to the real getent.
cat > "$H/bin/getent" <<'EOF'
#!/bin/bash
case "$*" in
  "group hermes"|"passwd hermes") exit 2 ;;
  "group systemd-journal") echo "systemd-journal:x:999:"; exit 0 ;;
  "group adm") echo "adm:x:4:"; exit 0 ;;
  *) exec /usr/bin/getent "$@" ;;
esac
EOF
cat > "$H/bin/id" <<'EOF'
#!/bin/bash
case "$*" in
  hermes) exit 0 ;;
  "-u hermes"|"-u") echo 3720; exit 0 ;;
  "-nG hermes") echo "3720 hermes adm systemd-journal"; exit 0 ;;
  *) exec /usr/bin/id "$@" ;;
esac
EOF
# stub journalctl: the diag positive test must be deterministic. NOTE the
# absolute shebang: it gets symlinked into the jailed PATH, where `env bash`
# cannot resolve (PATH has no /usr/bin) — real harness lesson, RUN 1.
cat > "$H/bin/journalctl" <<'EOF'
#!/bin/bash
case "$*" in *--no-pager*) exit 0 ;; *) exit 1 ;; esac
EOF
chmod +x "$H/bin"/*
export SUDOERS_FILE="$H/etc/sudoers.d/hermes"
export PATH="$H/bin:$PATH"

# ================= RUN 1: happy path (MONITOR + DIAG) =========================
echo "== RUN 1: setup + rbash boundary =="
OUT="$(run_setup DIAG_ALLOW="$H/bin/journalctl -b -1 --no-pager|$H/bin/journalctl --list-boots --no-pager" 2>&1)"; RC=$?
[[ $RC -eq 0 ]] && ok "setup exit 0" || { bad "setup exit $RC"; echo "$OUT" | sed 's/^/  | /'; }
echo "$OUT" | tail -4 | sed 's/^/  | /'
tg "authorized_keys: command= backstop" 'command="' "$H/srv/hermes/.ssh/authorized_keys"
tg "authorized_keys: key options" 'no-port-forwarding,no-agent-forwarding' "$H/srv/hermes/.ssh/authorized_keys"
tg "wrapper: rbash exec branch"    'exec /bin/bash -r -c "$SSH_ORIGINAL_COMMAND"' "$H/bin/hermes-shell"
grep -qE 'exec /bin/bash -r$' "$H/bin/hermes-shell" && ok "wrapper: interactive rbash branch" || bad "wrapper: interactive rbash branch missing"
tg "wrapper: jailed PATH set"      "PATH=$H/jailbin" "$H/bin/hermes-shell"
tg "sudoers: exact diag grant"     "NOPASSWD: $H/bin/journalctl -b -1 --no-pager" "$H/etc/sudoers.d/hermes"
no  "sudoers: no wildcard on diag" "NOPASSWD: $H/bin/journalctl -b -1 --no-pager *" "$H/etc/sudoers.d/hermes"
tg "sshd drop-in: Match all"       'Match all' "$H/sshd_config.d/hermes.conf"
tg "drop-in: ForceCommand"         "ForceCommand $H/bin/hermes-shell" "$H/sshd_config.d/hermes.conf"
tg "manifest: MODE=nodocker"       'MODE=nodocker' "$H/etc/manifest.env"
tg "manifest: DIAG_ALLOW recorded" "$H/bin/journalctl -b -1 --no-pager" "$H/etc/manifest.env"
tg "manifest: HERMES_ACCESS_HOME recorded" "HERMES_ACCESS_HOME=$H/srv/hermes" "$H/etc/manifest.env"
[[ ! -e "$H/poison" ]] && ok "ambient HERMES_HOME ignored (no poison dir)" || bad "ambient HERMES_HOME used as target home"
"$SSHD_BIN" -t -f "$H/etc/sshd_config" 2>/dev/null && ok "real sshd -t accepts merged config" || bad "real sshd -t rejects merged config"
# jailed PATH contents: only curated read-only tools
JL="$(ls "$H/jailbin" 2>/dev/null | tr '\n' ' ')"
echo "  jailed PATH contents: $JL"
if [[ "$JL" == *find* || "$JL" == *awk* || "$JL" == *perl* || "$JL" == *python* || "$JL" == *sed* || "$JL" == *tar* || "$JL" == *bash* ]]; then
  bad "jailed PATH contains a dangerous binary: $JL"
else
  ok "jailed PATH free of dangerous binaries"
fi
# wrapper chain through stub sudo: rbash + curated PATH
JOUT="$(SSH_ORIGINAL_COMMAND='id -u' "$H/bin/hermes-shell" 2>&1)"; RC=$?
[[ $RC -eq 0 && "$JOUT" == "3720" ]] && ok "rbash branch: id -u returns confined uid 3720" || bad "rbash id -u: rc=$RC out='$JOUT'"
XOUT="$(SSH_ORIGINAL_COMMAND='/bin/cat /etc/hostname' "$H/bin/hermes-shell" 2>&1)"; RC=$?
[[ $RC -ne 0 ]] && ok "rbash rejects slash-qualified command" || bad "rbash ALLOWED slash-qualified command: $XOUT"
COUT="$(SSH_ORIGINAL_COMMAND='cd /tmp' "$H/bin/hermes-shell" 2>&1)"; RC=$?
[[ $RC -ne 0 ]] && ok "rbash rejects cd" || bad "rbash ALLOWED cd: $COUT"
ROUT="$(SSH_ORIGINAL_COMMAND='cat /etc/shadow' "$H/bin/hermes-shell" 2>&1)"; RC=$?
[[ $RC -ne 0 ]] && ok "shadow file NOT readable as confined uid" || bad "cat /etc/shadow SUCCEEDED (permissions hole?)"
DOUT="$(SSH_ORIGINAL_COMMAND="$H/bin/journalctl -b -1 --no-pager" "$H/bin/hermes-shell" 2>&1)"; RC=$?
[[ $RC -eq 0 ]] && ok "exact diag argv through wrapper->sudo chain" || bad "diag exact argv rc=$RC: $DOUT"
MOUT="$(SSH_ORIGINAL_COMMAND="x-mutated $H/bin/journalctl -b -1 --no-pager" "$H/bin/hermes-shell" 2>&1)"; RC=$?
[[ $RC -ne 0 ]] && ok "mutated diag argv falls to jailed branch and fails" || bad "mutated diag argv reached host"

# ================= RUN 2: validation aborts ===================================
echo "== RUN 2: validation aborts =="
drej() { local n="$1"; shift; if run_setup "$@" >/dev/null 2>&1; then bad "$n (accepted!)"; else ok "$n"; fi; }
HERMES_PUBKEY_OVERRIDE="not-a-key" drej "invalid pubkey rejected" || true
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAnotherFakeKeyForFallbackTest x\n' > "$H/home/hermes.pub"
HERMES_PUBKEY_OVERRIDE="" drej "missing pubkey rejected even with ./hermes.pub"
rm -f "$H/home/hermes.pub"
drej "diag with shell metachar rejected" DIAG_ALLOW="/usr/bin/journalctl -b -1; rm -rf /"
drej "diag non-allowlisted first token rejected" DIAG_ALLOW="/usr/bin/tee /etc/pwned"
drej "diag relative path rejected" DIAG_ALLOW="journalctl -b -1"
drej "diag leading-space entry rejected" DIAG_ALLOW=" /usr/bin/journalctl -b -1"
drej "diag missing binary rejected" DIAG_ALLOW="/usr/bin/nonexistent-tool -x"

# ================= RUN 3: re-run idempotency ==================================
echo "== RUN 3: idempotent re-run =="
O2="$(run_setup DIAG_ALLOW="$H/bin/journalctl -b -1 --no-pager" 2>&1)"; RC=$?
[[ $RC -eq 0 ]] && ok "re-run exit 0" || { bad "re-run exit $RC"; echo "$O2" | sed 's/^/  | /'; }

# ================= RUN 4: verify script =======================================
echo "== RUN 4: verify =="
VOUT="$(run_verify 2>&1)"; VRC=$?
echo "$VOUT" | grep -E 'PASS|FAIL|VERIFY RESULT' | sed 's/^/  | /'
[[ $VRC -eq 0 ]] && ok "verify exit 0" || bad "verify exit $VRC"

# ================= RUN 5: rollback ============================================
echo "== RUN 5: rollback =="
RQ="$(run_rollback 2>&1)"; RRC=$?
echo "$RQ" | tail -3 | sed 's/^/  | /'
[[ $RRC -eq 0 ]] && ok "rollback exit 0" || bad "rollback exit $RRC"
[[ ! -e "$H/bin/hermes-shell" ]] && ok "wrapper removed" || bad "wrapper still present"
[[ ! -e "$H/etc/sudoers.d/hermes" ]] && ok "sudoers removed" || bad "sudoers still present"
[[ ! -e "$H/sshd_config.d/hermes.conf" ]] && ok "sshd drop-in removed" || bad "drop-in still present"
grep -q "rolled back" "$H/srv/hermes/.ssh/authorized_keys" 2>/dev/null && ok "credential emptied first (marker present)" || bad "authorized_keys not emptied"
[[ -d "$H/srv/hermes" ]] && ok "/srv/hermes kept after rollback" || bad "/srv/hermes deleted (userdel -r behaviour leaked?)"
"$SSHD_BIN" -t -f "$H/etc/sshd_config" 2>/dev/null && ok "sshd config valid after rollback" || bad "sshd config broken after rollback"

echo
echo "HARNESS RESULT: $PASS pass / $FAIL fail"
(( FAIL == 0 )) || exit 1
