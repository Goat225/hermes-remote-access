# hermes-remote-access

**Least-privilege remote access for Hermes agents — read-only SSH jails,
exact-argv allowlists, and no-Docker rbash across Linux, Windows, Proxmox, and
OpenWrt.**

Give a Hermes agent the ability to read logs, inspect resources and — where
explicitly granted — touch a named config directory or restart a named service,
without handing over a shell with sudo or a root key.

> **Security-first project.** Every tier is built from narrow, auditable
> boundaries. Read the tier you plan to deploy before running it. ACT and ADMIN
> tiers grant real capability; treat the matching keys accordingly.

## What's in the box

| Platform | Tier | Guide | Scripts |
|---|---|---|---|
| Linux (Docker) | MONITOR (read-only) | [`docs/linux-docker.md`](docs/linux-docker.md) | `scripts/linux/hermes_access_setup.sh` |
| Linux (Docker) | ACT (named config + restart) | same | same with `ACT_TIER=1` |
| Linux (no Docker) | MONITOR + DIAG (rbash) | [`docs/linux-nodocker-rbash.md`](docs/linux-nodocker-rbash.md) | `scripts/linux/hermes_access_setup_nodocker.sh` |
| Windows 10/11 | MONITOR / ACT / ADMIN | [`docs/windows-openssh.md`](docs/windows-openssh.md) | `scripts/windows/*.ps1` |
| Proxmox VE / PBS | SSH jail + read-only API tokens | [`docs/proxmox.md`](docs/proxmox.md) | no-Docker scripts + API notes |
| OpenWrt (dropbear) | key-only (no sandbox) | [`docs/openwrt-dropbear.md`](docs/openwrt-dropbear.md) | manual key install |

Also included:

- [`docs/architecture.md`](docs/architecture.md) — the three-layer model, fail-closed deploy order, verification contract
- [`docs/threat-model.md`](docs/threat-model.md) — exactly what each tier can and cannot do
- [`docs/operations.md`](docs/operations.md) — keys, deploy, verify, rotate, rollback, host-bound deploy pattern
- [`docs/troubleshooting.md`](docs/troubleshooting.md) — field-tested failure modes (Linux, Windows, Proxmox, OpenWrt)
- [`docs/windows-gui-automation.md`](docs/windows-gui-automation.md) — driving a Windows GUI over SSH from the console session (ADMIN tier)
- [`docs/proxmox-api-reference.md`](docs/proxmox-api-reference.md) — read-only API map, UPID formats, pagination, job inventory
- `skills/hermes-ssh-least-privilege/` — the Hermes agent skill (same name as the playbook) + references
- `tests/` — local harnesses and Windows acceptance sweeps

## Requirements

- **Linux Docker build**: rootful Docker, OpenSSH with `Match`/`ForceCommand`, root once for deploy; `acl` for ACT; optional `smartmontools`, `mdadm`, `sysstat`, Samba for diagnostics.
- **Linux no-Docker build**: Debian/Ubuntu or similar with `bash`, `sshd`; root once; no Docker required.
- **Windows**: Windows 10/11, OpenSSH Server optional capability (needs Windows Update access if absent), elevated PowerShell.
- **Proxmox**: PVE/PBS host with SSH; root for token creation (`pveum`, `proxmox-backup-manager`).
- **OpenWrt**: dropbear-based unit; root SSH access for key install.
- **Hermes side**: `ssh` client; optional `python3` for helper/test scripts.

No specific Hermes version is required by the scripts themselves; the skill
uses standard Hermes skill loading.

## Quick start — Linux Docker MONITOR

```bash
# On the Hermes host
ssh-keygen -t ed25519 -N '' -C "hermes@$(hostname)" -f ~/.ssh/hermes-box1
scp -r hermes-remote-access/ root@box1:/root/

# On box1 (as root, interactive)
HERMES_PUBKEY="$(cat ~/.ssh/hermes-box1.pub)" \
  bash scripts/linux/hermes_access_setup.sh
bash scripts/linux/hermes_verify.sh

# From the Hermes host
ssh -i ~/.ssh/hermes-box1 hermes@box1 'echo hi && cat /proc/loadavg'
```

ACT adds `ACT_TIER=1 RESTART_ALLOW="app1 app2" CONFIG_DIRS="/srv/appdata/app1 /srv/appdata/app2"`.
Full options and diagnostics grants: [`docs/linux-docker.md`](docs/linux-docker.md).

## Use it as a Hermes skill (tap)

The repository ships a Hermes skill in `skills/hermes-ssh-least-privilege/` and
is structured as a tap:

```bash
# clone the repo somewhere Hermes can read (the skill expects this path)
git clone https://github.com/smoke007/hermes-remote-access ~/hermes-remote-access

# option A — add as a tap, then install from the hub
hermes skills tap add smoke007/hermes-remote-access
hermes skills install smoke007/hermes-remote-access/skills/hermes-ssh-least-privilege

# option B — point Hermes at the cloned skills directory via config
#   skills: { external_dirs: ["~/hermes-remote-access/skills"] }
```

The skill is a thin operator playbook: it tells the agent when to use which
tier, the hard rules, and the verification contract; the actual scripts live at
the repository root. The public skill is phrased to pass Hermes's skill scanner;
if an install asks for `--force`, review the scan findings first.

## How the boundary works (short version)

1. **Account** — dedicated key-only account (uid/gid 3720), key line with a
   `command="<wrapper>"` backstop.
2. **Shell boundary** — `ForceCommand` drops every session into a read-only,
   no-network container (Docker build) or an rbash PATH jail (no-Docker build).
   Mounts define what Hermes can see.
3. **Host power** — only an exact-argv privilege allowlist: named restarts on
   ACT boxes, fixed-argv read-only diagnostics for monitoring. No docker group,
   no broad sudo, no docker socket.

Deployment is fail-closed: container → wrapper/allowlist → sshd → account and key
last. Rollback removes the credential first. Full details:
[`docs/architecture.md`](docs/architecture.md) and
[`docs/threat-model.md`](docs/threat-model.md).

## Verify

```bash
bash scripts/linux/hermes_verify.sh             # Docker build; exit 0 = pass
bash scripts/linux/hermes_verify_nodocker.sh    # no-Docker build
unshare -Urm bash tests/harness.sh <scratch-dir>          # 120 assertions
unshare -Urm bash tests/harness_nodocker.sh <scratch-dir> # 35 assertions
```

Windows acceptance sweeps: `tests/windows_verify.sh`,
`tests/windows_verify_act.sh`, `tests/windows_verify_admin.sh` (see
`tests/README.md`).

## Rollback

```bash
bash scripts/linux/hermes_rollback.sh           # Docker build (credential first)
bash scripts/linux/hermes_rollback_nodocker.sh  # no-Docker build
```

Windows rollback and the ADMIN-tier membership caveat: see
[`docs/windows-openssh.md`](docs/windows-openssh.md).

## License

**MIT + Commons Clause** — free to use, modify and share for any purpose;
you may **not sell** the software or a product/service whose value derives
substantially from it. See [`LICENSE`](LICENSE) for the exact terms.

Copyright (c) 2026 smoke007.
