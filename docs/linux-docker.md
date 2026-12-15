# Linux — Docker MONITOR / ACT

## Requirements

- Linux host running rootful Docker and OpenSSH (sshd with `Match`/`ForceCommand`)
- root access once for deployment (interactive root or `sudo` password)
- `acl` package for ACT tier (`setfacl`)
- optional: `smartmontools`, `mdadm`, `sysstat`, Samba (`smbstatus`) for the
  diagnostics extensions

## Quick start

```bash
# 1. On the Hermes host: one ed25519 key per target server
ssh-keygen -t ed25519 -N '' -C "hermes@$(hostname)" -f ~/.ssh/hermes-box1

# 2. Copy this repo and the public key to the server
scp -r hermes-remote-access/ root@box1:/root/
scp ~/.ssh/hermes-box1.pub root@box1:/root/hermes-box1.pub

# 3. On the server (as root) — MONITOR
cd /root/hermes-remote-access
HERMES_PUBKEY="$(cat /root/hermes-box1.pub)" \
  bash scripts/linux/hermes_access_setup.sh

# ACT: named config dirs (must exist, unique basenames) + exact restart names
HERMES_PUBKEY="$(cat /root/hermes-box1.pub)" \
  ACT_TIER=1 RESTART_ALLOW="app1 app2" \
  CONFIG_DIRS="/srv/appdata/app1 /srv/appdata/app2" \
  bash scripts/linux/hermes_access_setup.sh

# 4. Verify on the host (read-only, exit-coded)
bash scripts/linux/hermes_verify.sh

# 5. From the Hermes host
ssh -i ~/.ssh/hermes-box1 hermes@box1 'echo hi && cat /proc/loadavg'
```

Run setup/verify/rollback from an interactive root session. Do **not** leave a
blanket passwordless privilege rule on the box — the only persistent allowlist
should be the confined account's exact-argv entries.

## Configuration (environment variables)

| Variable | Meaning |
|---|---|
| `HERMES_PUBKEY` | required; the account's public key (or a `hermes.pub` in cwd) |
| `HERMES_UID` / `HERMES_GID` | default `3720` — never 1000 (first human user) |
| `ACT_TIER=1` | enables named config dirs + restart allowlist |
| `RESTART_ALLOW` | space-separated exact container names for `docker restart` |
| `CONFIG_DIRS` | space-separated absolute host dirs mounted rw with ACLs; must exist, unique basenames |
| `DIAG_ALLOW` | pipe-separated fixed-argv host diagnostics (see below) |
| `SMART_DEVS` | block devices, or `auto` (resolved at deploy) |
| `MD_DEVS` | md arrays, or `auto` |
| `DOCKER_READ=1` | grants `docker ps -a` + `docker stats --no-stream` |
| `DOCKER_LOGS` | `auto` or explicit space-separated container names |
| `DOCKER_LOG_TAIL` | tail length for log grants (default 200) |
| `RO_DIRS` | pipe-separated host dirs exposed read-only under `/rologs/<basename>` |
| `IMAGE` | sandbox image (pin by digest for reproducibility) |
| `WS`, `HERMES_ACCESS_HOME` | container name (default `hermes-ws`) and target account home on the host (default `/srv/hermes`; container scratch is `$HERMES_ACCESS_HOME/data`). Deliberately not Hermes Agent's `HERMES_HOME`. |

Every constant is env-overridable; the script header holds the defaults and is
the authoritative list. `scripts/linux/hermes_access_setup.sh --help`-style
header comments are generated from the same variables as the wrapper and the
allowlist.

## What gets created

- `hermes` account: uid/gid 3720, shell into the wrapper via sshd
  `ForceCommand`; key line with `command="…"` + no-forwarding/no-user-rc
- `hermes-ws` container (hardening listed in `architecture.md`)
- wrapper `/usr/local/bin/hermes-shell`, privilege allowlist drop-in
- sshd drop-in `/etc/ssh/sshd_config.d/hermes.conf`, `LogLevel VERBOSE`
- manifest `/etc/hermes-access.env` (mode 600)

## Diagnostics layer

`DIAG_ALLOW` gives the agent fixed-argv read-only host tools that the jail
cannot see (host PIDs, host journald, samba state). Rules enforced by the
setup script:

- first token's basename must be in the hard-coded read-only allowlist
  (`iostat pidstat sar mpstat vmstat smbstatus nfsstat nfsiostat dmesg ss
  journalctl lsof`)
- absolute path required; no shell metacharacters; no `:` (breaks the
  privilege-file syntax)
- entries are frozen into the manifest; re-run setup after installing tools
- the agent must send the **exact** argv (byte-for-byte); anything else falls
  to the jailed branch

Generators:

- `SMART_DEVS=auto` runs `smartctl --scan-open` at deploy time; NVMe controllers
  (`/dev/nvme0`) are expanded to namespace block devices (`/dev/nvme0n1`, not
  partitions); non-block devices are dropped. Explicit lists are accepted.
- `MD_DEVS=auto` reads `/proc/mdstat`.
- `DOCKER_READ=1` grants `docker ps -a` and `docker stats --no-stream` — the
  living pair. `ps -a` shows containers created after deploy.
- `DOCKER_LOGS=auto` freezes `docker logs --tail N --timestamps <name>` for
  containers **running** at re-run time; crash-looping containers need an
  explicit name list or a re-run once they are stably running. A container
  created later has no log grant until the next re-run.
- `RO_DIRS` are for app logs outside `/var/log` (paths may contain spaces,
  hence pipe-separated).

`docker` is deliberately not in the general diagnostics allowlist and
`docker inspect` is never granted.

## Field notes that prevent real failures

- **Check the deployed argv from the target host's verify output, never from
  another host.** Absolute paths differ per distro (`/usr/bin/dmesg` vs
  `/usr/sbin/dmesg`), and a wrong-path argv looks like “tool missing”.
- **`command not found` from a diagnostic argv means the grant is not deployed
  or the string drifted — it is not an outage.** Sample counts drift most often
  (`pidstat -d 1 5` vs granted `-d 1 10`). Re-run setup on the box to refresh.
- **Kernel/userland facts inside the jail:** `/proc/cpuinfo`, `/proc/loadavg`,
  `/proc/meminfo`, `/proc/diskstats`, `/proc/mdstat` are the host's (procfs is
  not namespaced). `/proc/<pid>/io` is root-only and host PIDs are invisible.
  `/proc/net/*` is empty in the container (`--network none`) — never read that
  as “no connections”.
- **`sshd -T … | grep -q` under `pipefail`** SIGPIPEs sshd and reports failure
  on a passing check. Capture output first, then match.
- **Socket-activated sshd hosts** (`ssh.socket`): `/run/sshd` may be absent;
  `mkdir -p /run/sshd` before every `sshd -t/-T`. `systemctl reload ssh` can
  briefly kill the listener (SIGHUP bind collision) — verify the new config
  from outside after reload.
- **A drop-in Match block** should end with `Match all` and be verified in both
  directions (`sshd -T -C user=hermes` has ForceCommand; `-C user=root` still
  has its subsystem). Modern OpenSSH ends Match at file EOF; the terminator
  makes it version-proof.
- **Docker engine restarts can desync running containers**
  (`BaseFS of container … unexpectedly empty`, `no containerd Task set`).
  Repair: `docker rm -f hermes-ws`, then re-run setup. `/srv/hermes/data`
  survives. Exclude the workspace container from image auto-updaters or pin
  `IMAGE` by digest.
- **`docker exec` without `--user` inherits the container's user.** The
  verify script's exec checks run as the confined uid intentionally; the
  wrapper's argv pins `--user 3720\:3720` (colon escaped for the privilege-file
  parser, literal colon in the wrapper).
- **Duplicate `-v` destinations** fail at container create. Key mount points
  by config-dir basename; do not repeat one.
- **Single-file bind mounts break** on inode-replacing editors — bind the
  config directory.
- **`smartctl --scan-open` lists NVMe controllers**, and some NVMe drives exit
  non-zero while returning valid data. Judge by output (`SMART overall-health
  self-assessment test result`, `Critical Warning: 0x00`), not exit code.
- **`/proc/pressure/io` `avg300` is a trailing window** — a burst that already
  ended still reads as a crisis. Re-read after a few minutes before calling
  saturation.
- **`sshd -T` does not expand `Match User` ForceCommand** — assert directly from
  the config/drop-in file.
- **`--network none`** means no route even to the host itself; probes to a
  published port from inside fail by design.
- **Container user namespaces are absent:** `hostname`, `systemctl`, `dpkg -l`
  inside the jail describe the sandbox (container id), not the host. Active
  OpenWrt/LXC/Windows behaviors are documented in their own guides.
- **Ledger of what changed** is in `CHANGELOG.md`.

## Verify and rollback

```bash
bash scripts/linux/hermes_verify.sh      # exit 0 = pass; cron-safe
bash scripts/linux/hermes_rollback.sh    # asks to type UNINSTALL; -y for automation
```

Rollback removes the key line first (works even if Docker is down), then the
container, generated config, account and group. `/srv/hermes` data stays.

After deployment, remove the staged package from the server so a stale editable
copy does not linger.
