# Operations

Standard lifecycle for every host: key generation → deploy → verify → use →
rotate/revoke. Keep it boring; keep it reversible.

## 1. Key generation (one per host)

```bash
ssh-keygen -t ed25519 -N '' -C "hermes@<your-control-host>" -f ~/.ssh/hermes-<host>
```

No passphrase — Hermes runs non-interactively. Keep the private key only on the
control host where Hermes runs. Give setup only the **public** key.

## 2. Deploy

Stage the repo on the target and run the setup script as root from an
interactive session (do not leave a broad passwordless privilege rule around):

```bash
# 1. On the Hermes host: stage the repo and the public key on the target
scp -r hermes-remote-access/ root@<host>:/root/
scp ~/.ssh/hermes-<host>.pub root@<host>:/root/hermes-<host>.pub

# 2. On the target as root, from the staged repo
cd /root/hermes-remote-access
# Linux Docker host (MONITOR):
HERMES_PUBKEY="$(cat /root/hermes-<host>.pub)" bash scripts/linux/hermes_access_setup.sh
# Linux no-Docker host:
HERMES_PUBKEY="$(cat /root/hermes-<host>.pub)" bash scripts/linux/hermes_access_setup_nodocker.sh
# Windows: see docs/windows-openssh.md (elevated PowerShell, required parameters)
```

Platform guides: `linux-docker.md`, `linux-nodocker-rbash.md`,
`windows-openssh.md`, `proxmox.md`, `openwrt-dropbear.md`.

After deployment remove the staged copy from the target
(`rm -rf /root/hermes-remote-access`) so an editable header does not linger.

## 3. Verify (both sides)

On-host, read-only, exit-coded:

```bash
bash scripts/linux/hermes_verify.sh            # Docker build
bash scripts/linux/hermes_verify_nodocker.sh   # no-Docker build
```

From the Hermes host:

```bash
ssh -i ~/.ssh/hermes-<host> hermes@<host> 'echo hi && cat /proc/loadavg'
ssh -i ~/.ssh/hermes-<host> hermes@<host> 'touch /etc/nope'   # FAIL: Read-only file system (Docker build)
```

Expected deny output is a jailed error (`docker: not found` / `Read-only file
system`) — **not** a connection error. A connection error means the sandbox
container is down (fail-closed); investigate that.

Windows sweeps: `tests/windows_verify.sh` (MONITOR),
`tests/windows_verify_act.sh` (ACT), `tests/windows_verify_admin.sh` (ADMIN).
Parameters via env: `HOST`, `USERNAME`, `KEY`, `EXPECT_HOST`.

The verify scripts are cron-friendly (exit 0 = pass). Running them on a schedule
on the host catches drift; add an external SSH sentinel from the Hermes host to
catch “host is down” as well.

## 4. Use

Point Hermes's SSH tooling at `<user>@<host>` with the host-specific key. On the
Linux Docker build `ForceCommand` keeps exec-based command tools working; SFTP
and SCP to that account fail by design. On the no-Docker build, plain
`ssh`-style command execution works with jailed commands.

- Send grant argvs **verbatim**. Never pipe, append flags, or chain commands in
  the remote string; filter/parse output locally.
- For no-Docker rbash, invoke whitelisted commands bare and avoid redirection.

## 5. Re-run / idempotency

Re-running setup is safe. On the Docker build it recreates the container (any
running exec session ends) and preserves `/workspace` data. Frozen grant sets
(per-device SMART argv, per-container log grants, DIAG argv) are refreshed only
by a re-run:

- new container → appears in `docker ps -a` right away, but needs a re-run for a
  log grant
- disk swap / new array → re-run for per-device SMART/MD argv
- package upgrade moving a binary → re-run so DIAG argv absolute paths match

Probe every argv you depend on after a re-run; a missing grant looks like
`command not found` inside the jail.

## 6. Host-bound one-shot deploy pattern (recommended for multi-host fleets)

The generic setup script defaults to `./hermes.pub` when `HERMES_PUBKEY` is
unset. On a control host holding keys for several machines, that fallback is a
footgun: a re-run without the variable overwrites the target's key file with
whatever `hermes.pub` happens to be in the current directory.

The safe pattern for a fleet is a tiny host-specific wrapper script:

- checks `hostname` matches the expected target and aborts otherwise
- embeds (or pins) that host's public key, and aborts if a local copy disagrees
- freezes the host's constants (config dirs, restart list, diagnostics) so
  re-runs are byte-identical
- calls the generic setup script sitting next to it
- prints the container list whose log grants the next re-run will freeze

Always pass `HERMES_PUBKEY` explicitly when running the generic script by hand
(after staging the public key on the target):

```bash
sudo env HERMES_PUBKEY="$(cat /root/hermes-<host>.pub)" bash scripts/linux/hermes_access_setup.sh
```

## 7. Key rotation

1. Generate a new keypair with the same filename pattern.
2. Re-run setup with the new **public** key (this rewrites the account's key
   file; old key stops working immediately).
3. Verify from the Hermes host with the new key before deleting the old one.
4. Remove the old private key and any old `known_hosts` entry if applicable.

## 8. Rollback / revoke

```bash
bash scripts/linux/hermes_rollback.sh           # Docker build
bash scripts/linux/hermes_rollback_nodocker.sh  # no-Docker build
```

Rollback removes the credential **first** (so it works even if Docker is down),
then container, generated config, account and group; it reports each step and
exits non-zero if incomplete. It asks you to type `UNINSTALL` (`-y` for
automation). `userdel` runs **without** `-r`: `/srv/hermes` data stays on disk —
delete it manually when certain.

Windows rollback: see `windows-openssh.md`. `30-rollback-admin.ps1` is required
to remove Administrators membership — reinstalling the MONITOR wrapper leaves the
account in Administrators.

## 9. Audit trail

sshd runs with `LogLevel VERBOSE` for the managed account and privilege use is
logged by the host (sudo logs / Windows event log). On Linux the jail can read
those logs because it has read-only `/var/log` and the journal groups — that is
deliberate audit visibility. Verify's “log readability” section reports honestly
which log sources work on each host.

## 10. Aftercare checklist

- [ ] On-host verify exits 0
- [ ] Hermes-side probe succeeds and a negative control fails closed
- [ ] `known_hosts` pinned (compare fingerprints before first connect)
- [ ] staged package removed from the target
- [ ] host key reserved in DHCP/DNS if applicable
- [ ] rollback command recorded in the host's runbook
