# Linux — no-Docker rbash build (MONITOR + DIAG)

Use this on hosts that cannot run Docker (small boards, single-board computers,
systemd LXC containers, appliances). The model keeps the three boundaries of the
Docker build but replaces the container with a **restricted bash (rbash)** shell.

## What you get

- `hermes` account with uid/gid 3720 and `rbash` as its shell
- `PATH` locked to root-owned `/usr/local/hermes-bin` — curated read-only
  symlinks: `cat ls head tail grep df free uptime wc du uname id hostname ps
  journalctl tee`
- exact-argv privilege allowlist for fixed diagnostics (same contract as Docker
  build)
- account added to `adm` and `systemd-journal` so journals/syslog are readable
  without privilege escalation

### What rbash does and does not do

- refuses command names containing `/` — tools must be invoked **bare**
- refuses output redirection (`2>/dev/null`, `> file`)
- refuses `PATH`/`SHELL` changes
- **allows pipes** to jailed-path binaries (e.g. `journalctl … | grep`)
- absolute paths still work as **arguments** (`cat /proc/410/stat`,
  `ls /lib/modules/...`)
- confinement is **LITE** — no read-only rootfs, no network namespace. It stops
  accidents and casual escalation, not a determined attacker. There is no ACT
  tier; only MONITOR + DIAG.

## Requirements

- Debian/Ubuntu or DietPi/Debian-derived host with `bash`, `sshd` (or dropbear
  managed separately — see OpenWrt guide)
- root access once for deployment
- optional: `smartmontools`, `mdadm`, `sysstat` for diagnostics

## Quick start

```bash
# from the Hermes host: one key per target, stage the repo + public key
ssh-keygen -t ed25519 -N '' -C "hermes@$(hostname)" -f ~/.ssh/hermes-hostname
scp -r hermes-remote-access/ root@<host>:/root/
scp ~/.ssh/hermes-hostname.pub root@<host>:/root/hermes-hostname.pub

# on the host as root:
cd /root/hermes-remote-access
HERMES_PUBKEY="$(cat /root/hermes-hostname.pub)" \
DIAG_ALLOW="/usr/bin/journalctl -b -n 200 --no-pager|/usr/bin/journalctl -p 3 -b --no-pager|/usr/sbin/dmesg -T" \
  bash scripts/linux/hermes_access_setup_nodocker.sh

bash scripts/linux/hermes_verify_nodocker.sh
```

`scripts/linux/hermes_access_setup_nodocker.sh` accepts the same diagnostics
variables (`DIAG_ALLOW`, `SMART_DEVS`, `MD_DEVS`), plus `HERMES_PUBKEY`,
`HERMES_UID`, `HERMES_GID`. There is no `ACT_TIER` / `CONFIG_DIRS` / `RO_DIRS`
in this variant (those need container mounts or ACL tooling).

## Deployment notes

- Deployment order is fail-closed, same as Docker: generated wrapper +
  allowlist (validated) → sshd drop-in (validated, `Match all`, reload) →
  account + key last. A manifest `/etc/hermes-access.env` records constants and
  is sourced by verify/rollback.
- The account's key line carries its own `command="<wrapper>"` backstop plus
  no-forwarding options. `PermitTTY` is required for the interactive branch.
- `DIAG_ALLOW` entries must be absolute-path fixed argv with no `:` and no shell
  metacharacters; first token must be in the read-only allowlist. Validate with
  a dry run if the script offers one.
- SMART/MD device lists: resolve at deploy time. On hosts where
  `smartctl --scan-open` misses virtio disks (`/dev/vd*`), fall back to
  `lsblk -dn -o NAME,TYPE` and pass explicit block devices; never pass an empty
  or `auto`-resolved-to-zero list (the setup script aborts fail-closed).
- Hostnames/LXC: some hosts have no block devices at all — omit SMART/MD
  instead of guessing.

## Field notes (rbash + no-Docker)

- **Read-only probe pattern:** invoke whitelisted commands bare. `bash`,
  `bash -s` and `/usr/bin/...` command names fail with `restricted: cannot
  specify '/' in command names`; `2>/dev/null` fails with `restricted: cannot
  redirect output`. Absolute paths work as arguments.
- **No `tailscale`, `ip`, `iw`, `ss`, `awk`, `sed`, `sleep`, `top`, `pidof`,
  `vcgencmd`, `find`, `perl`, `python`, `tar`** in the locked PATH by design
  (they can exec or write). Widen nothing.
- **CPU / network deltas:** take two SSH calls separated by a local sleep and
  sample `/proc/<pid>/stat` (utime+stime fields 14/15) and `/proc/net/dev`.
  `ps %CPU` is a lifetime average, not a live reading.
- **Journal access** comes from group membership, not a privilege grant — plain
  `journalctl -u <unit> -n N` works bare. `journalctl` is in the jailed PATH.
- **Reboot-hang / journal persistence caveat:** a RAM-backed `/var/log` can be
  wiped on reboot; journald `Storage=auto` with an existing-but-empty
  `/var/log/journal` stays volatile. If crash forensics matter, use real-time
  file logging (rsyslog) or a journal snapshot service. Don't assume previous-boot
  journals survive.
- **Watchdog/firmware-specific behaviors** belong to the host's own runbook, not
  here; this repo only covers access.
- **The harness needs a `getent` stub** on hosts that already have a `hermes`
  system group (gid 987 etc.). The test harness ships one; real deployments
  should use a group GID that matches the script header or pass `HERMES_GID`.

## Verify and rollback

```bash
bash scripts/linux/hermes_verify_nodocker.sh
bash scripts/linux/hermes_rollback_nodocker.sh    # asks to type UNINSTALL; -y for automation
```

Verify asserts rbash boundary (a slash-containing command fails), the exact
privilege-argv allowlist, and negative controls. Tests:
`unshare -Urm bash tests/harness_nodocker.sh <scratch-dir>` — 35 assertions.

## Examples of useful grant sets

- **LXC / systemd app host**: boot/error journal tails for the app's units,
  `journalctl -t <syslog-tag>`, `ss -ltn`, optional `dmesg -T`. No SMART/MD on
  unprivileged LXC (no block devices exposed).
- **Single-board host**: `journalctl -b -n 500 --no-pager`, `journalctl -p 3 -b
  --no-pager`, `dmesg -T`, per-device SMART via `SMART_DEVS`, `df`/`free` from
  the jail PATH.
