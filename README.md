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
| Windows 11 | MONITOR / ACT / ADMIN | [`docs/windows-openssh.md`](docs/windows-openssh.md) | `scripts/windows/*.ps1` |
| Proxmox VE / PBS | SSH jail + read-only API tokens | [`docs/proxmox.md`](docs/proxmox.md) | no-Docker scripts + API notes |
| OpenWrt (dropbear SSH) | key-only (no sandbox) | [`docs/openwrt-dropbear.md`](docs/openwrt-dropbear.md) | manual key install |
| OpenWrt / GL.iNet (rpcd) | read-only API account (no shell) | [`docs/openwrt-rpcd-ubus-ro.md`](docs/openwrt-rpcd-ubus-ro.md) | `scripts/openwrt/` — ACL template + client |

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
- **Windows**: Windows 11, OpenSSH Server optional capability (needs Windows Update access if absent), elevated PowerShell.
- **Proxmox**: PVE/PBS host with SSH; root for token creation (`pveum`, `proxmox-backup-manager`).
- **OpenWrt**: dropbear-based unit; root SSH access for key install. Or, for
  read-only access without SSH, an rpcd/uhttpd with `uhttpd-mod-ubus` +
  `rpcd-mod-file` (owner runs the setup block once).
- **Hermes side**: `ssh` client; optional `python3` for helper/test scripts.

No specific Hermes version is required by the scripts themselves; the skill
uses standard Hermes skill loading.

## Quick start — Linux Docker MONITOR

```bash
# On the Hermes host
ssh-keygen -t ed25519 -N '' -C "hermes@$(hostname)" -f ~/.ssh/hermes-box1
scp -r hermes-remote-access/ root@box1:/root/
scp ~/.ssh/hermes-box1.pub root@box1:/root/hermes-box1.pub

# On box1 (as root, interactive)
cd /root/hermes-remote-access
HERMES_PUBKEY="$(cat /root/hermes-box1.pub)" \
  bash scripts/linux/hermes_access_setup.sh
bash scripts/linux/hermes_verify.sh

# From the Hermes host
ssh -i ~/.ssh/hermes-box1 hermes@box1 'echo hi && cat /proc/loadavg'
```

ACT adds `ACT_TIER=1 RESTART_ALLOW="app1 app2" CONFIG_DIRS="/srv/appdata/app1 /srv/appdata/app2"`.
Full options and diagnostics grants: [`docs/linux-docker.md`](docs/linux-docker.md).

## Install with Hermes

Run these commands on the machine where Hermes runs:

```bash
git clone https://github.com/smoke007/hermes-remote-access ~/hermes-remote-access
hermes skills install smoke007/hermes-remote-access/skills/hermes-ssh-least-privilege
# optional: add the repo as a tap so Hermes can browse its skills
hermes skills tap add smoke007/hermes-remote-access
```

You can also ask your Hermes agent:

> Install hermes remote access from https://github.com/smoke007/hermes-remote-access

On a fresh profile the agent has to clone the repository before it can read the
skill — the explicit commands above are the deterministic path.

The skill is a thin operator playbook: it tells the agent when to use which tier,
the hard rules, and the verification contract; the actual scripts live at the
repository root. If an install asks for `--force`, review the scan findings first.

## How to use it

Once the skill is loaded, tell Hermes which computer to connect and which tier to
deploy. For example:

> I would like to set up Hermes remote access to my Linux computer named `box1`.

or

> I would like to set up Hermes remote access to my Windows computer named `desk1`.

Hermes reads the matching guide in `docs/`, runs the deploy script, and verifies
the result. Pick the lowest tier that does the job:

| Tier | Hermes can… | Hermes cannot… | Use it when… |
|---|---|---|---|
| **MONITOR** | Read logs, resource usage, and fixed read-only diagnostics | Change anything on the host | Default starting point: monitoring and triage |
| **ACT** | Everything in MONITOR, plus exact-argv actions you name (restart a named service/container, write to a named config directory) | Run arbitrary commands or touch unlisted paths/services | You need the agent to fix a known, bounded problem |
| **ADMIN** | Full shell with administrator/user rights | Nothing — root-equivalent by design | Only on a test host, or when MONITOR/ACT truly cannot do the job |

**Platform availability:** Windows 11 supports MONITOR, ACT and ADMIN. Linux
(Docker) supports MONITOR and ACT. Linux without Docker and Proxmox are
MONITOR-only read-only jails (plus fixed diagnostics); OpenWrt has key-only SSH
with no sandbox, plus a read-only rpcd/ubus API account (no shell).

For most hosts, start with **MONITOR**. Move up to **ACT** only when you can name
the exact service or config directory; save **ADMIN** for disposable test
machines. See [`docs/threat-model.md`](docs/threat-model.md) for the full
capability matrix.

### Changing tiers later

- **Linux (Docker):** re-run `scripts/linux/hermes_access_setup.sh` with the
  settings for the tier you want — `ACT_TIER=1 RESTART_ALLOW="..." CONFIG_DIRS="..."`
  to move up to ACT, or `ACT_TIER=0` to move back to MONITOR. A downgrade re-run
  does not remove POSIX ACLs already granted on former ACT config directories;
  clear them with `setfacl`, or run the full rollback and redeploy for a clean reset.
- **Windows:** run `20-deploy-act.ps1` after MONITOR to add ACT, and
  `20-rollback-act.ps1` to return to MONITOR. `30-deploy-admin.ps1` upgrades to
  ADMIN; `30-rollback-admin.ps1` removes Administrators membership and restores
  the confined tier.
- **Linux no-Docker / Proxmox:** MONITOR-only — no ACT or ADMIN tier to switch to.
- **OpenWrt:** dropbear is key-only, no tier switch; the rpcd/ubus account is
  read-only by construction (no write group).

### Rollback / uninstall

Every tier has a documented way out. Rollback removes the credential first, so
access ends even if the service container is broken.

- **Linux (Docker):** `bash scripts/linux/hermes_rollback.sh` — asks you to type
  `UNINSTALL` (`-y` for automation). Removes the key line, container, wrapper,
  sudoers, sshd drop-in, account and group; `/srv/hermes` data is kept.
- **Linux (no Docker):** `bash scripts/linux/hermes_rollback_nodocker.sh`.
- **Windows:** `20-rollback-act.ps1` returns ACT → MONITOR; `30-rollback-admin.ps1`
  returns ADMIN → the previous confined tier. For full removal, use the MONITOR
  rollback commands in [`docs/windows-openssh.md`](docs/windows-openssh.md).
- **Proxmox:** run the no-Docker rollback for the SSH jail, then remove the API
  tokens (`pveum user token remove hermes-ro@pve hermes`; `proxmox-backup-manager
  user delete-token hermes-ro@pbs hermes`) and delete the secret files on the
  Hermes host.
- **OpenWrt:** remove the key line from `/etc/dropbear/authorized_keys` and delete
  the private key from the Hermes host. For the rpcd account: delete its `rpcd`
  login section, remove `/usr/share/rpcd/acl.d/hermes-readonly.json`, restart
  rpcd, and remove the `ROUTER_UBUS_*` vars from `.env` (see the guide).

Full commands and what each step leaves behind: [`docs/operations.md`](docs/operations.md)
§8 and the platform guides.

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
unshare -Urm bash tests/harness.sh <scratch-dir>          # 130 assertions
unshare -Urm bash tests/harness_nodocker.sh <scratch-dir> # 38 assertions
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
