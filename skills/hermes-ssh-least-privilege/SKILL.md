---
name: hermes-ssh-least-privilege
description: "Give Hermes least-privilege SSH access to any host."
version: 2.0.1
author: smoke007
license: "MIT + Commons Clause"
metadata:
  hermes:
    tags: [ssh, security, least-privilege, docker, sandbox, remote, windows, proxmox, openwrt]
    homepage: https://github.com/smoke007/hermes-remote-access
    related_skills: [hermes-agent]
---

# Hermes SSH Least-Privilege Access

Confined remote access for Hermes agents: read-only SSH jails, exact-command
allowlists, no-Docker rbash, Windows tiers, Proxmox, and OpenWrt.

## When to Use

- Giving Hermes SSH access to a Linux host (with or without Docker), a Windows 11
  host, a Proxmox VE / PBS host, or an OpenWrt appliance.
- Read-only access to an OpenWrt / GL.iNet appliance without a root SSH key —
  use the rpcd/ubus account (see the OpenWrt guide/reference).
- Choosing the lowest tier that does the job: MONITOR, ACT, or ADMIN.
- Deploying, verifying, or rolling back the `hermes-remote-access` stack.

## First step: get the scripts

The skill is the playbook; the scripts and full operator docs live in the
project repository. Clone it on the machine where Hermes runs:

```bash
git clone https://github.com/smoke007/hermes-remote-access ~/hermes-remote-access
```

Read the guide for your target before running anything:
- Docker Linux — `~/hermes-remote-access/docs/linux-docker.md`
- no-Docker Linux — `~/hermes-remote-access/docs/linux-nodocker-rbash.md`
- Windows — `~/hermes-remote-access/docs/windows-openssh.md`
- Proxmox — `~/hermes-remote-access/docs/proxmox.md`
- OpenWrt — `~/hermes-remote-access/docs/openwrt-dropbear.md`
- OpenWrt read-only (rpcd/ubus) — `~/hermes-remote-access/docs/openwrt-rpcd-ubus-ro.md`

## Tiers at a glance

| Target | Tier | What it gives |
|---|---|---|
| Linux + Docker | MONITOR | read-only jail: logs, scratch, host stats |
| Linux + Docker | ACT | + named app config dirs and exact per-container restarts |
| Linux (no Docker) | MONITOR + DIAG | rbash PATH jail + fixed-argv read-only diagnostics |
| Windows | MONITOR | standard account + PowerShell command allowlist |
| Windows | ACT | + named service start/stop and one config dir |
| Windows | ADMIN | full administrator — root-equivalent, test/provisioning only |
| Proxmox | SSH jail + API | no-Docker jail on PVE/PBS + read-only API tokens |
| OpenWrt / GL.iNet | rpcd/ubus read-only | read-only JSON-RPC account: no SSH, no shell, no write group |

Always use the lowest tier that does the job. ACT means the agent can rewrite
that app's config and restart it; ADMIN means it owns the host.

## Hard rules (each prevents a real compromise)

- One dedicated SSH key per target host; keep the private key only on the
  Hermes host. Never reuse a key across hosts.
- Never add the managed account to the Docker group and never grant bare
  `docker` subcommands. Restart is granted only per exact container name.
- Grant only exact, fixed command strings. Never allowlist a shell, interpreter,
  or a tool with state-changing modes; diagnostics use read-only flags only.
- Never mount the Docker socket into any container Hermes can reach.
- Pin the sandbox image by digest (or exclude the workspace container from
  image auto-updaters).
- Deploy fail-closed: container → wrapper/allowlist → sshd config → account
  and key last. Remove the credential first on rollback.
- One control host, many hosts: always pass the target's public key explicitly.
  Never let a default key file in the current directory decide the identity.
- Verify from both sides before calling deployment done (on-host verify script
  plus a read-only SSH probe and a negative control).
- OpenWrt rpcd accounts: omit `list write` entirely; the read-only ACL group is
  the boundary. Read-only is not secret-free — wireless config/status calls can
  reveal the Wi-Fi PSK.

## Procedure

1. Pick the target class, read its reference (below) and the repo guide.
2. Generate a per-host ed25519 key with no passphrase, e.g.
   `ssh-keygen -t ed25519 -N '' -C "hermes@<control-host>" -f <keyfile>`.
3. Stage the repo on the target and run the platform setup script as root from
   an interactive session, passing the public key explicitly. For Windows, use
   the elevated PowerShell deployment with its required parameters
   (`-ExpectedHostname`, `-HermesClientIp`, `-HermesPubKey`). For the OpenWrt
   rpcd account, hand the owner the root paste block from the guide — there is
   no installer script.
4. Run the on-host verify script and require exit 0.
5. From the Hermes host: pin the host key fingerprint, add an SSH alias, run a
   read-only probe, then a negative control that must fail closed.
6. Remove the staged repo copy from the target.

## References

- `references/linux-docker.md` — Docker MONITOR/ACT: options, diagnostics, pitfalls.
- `references/linux-nodocker.md` — rbash variant for hosts without Docker.
- `references/windows-openssh.md` — Windows MONITOR/ACT/ADMIN over OpenSSH.
- `references/proxmox.md` — PVE/PBS jail + read-only API tokens.
- `references/openwrt-rpcd-ubus.md` — OpenWrt/GL.iNet read-only rpcd/ubus account.
- `references/troubleshooting.md` — cross-platform symptom table.

Full detail lives in the repo's `docs/` directory; this skill is the quick
operator contract, not a substitute for it.
