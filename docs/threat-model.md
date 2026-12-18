# Threat model

What each tier allows an agent to do — and what it deliberately does not do.
Pick the lowest tier that does the job.

## Capability matrix

| Build / tier | Can read | Can write | Host actions | Isolation boundary |
|---|---|---|---|---|
| Linux Docker **MONITOR** | `/var/log` (ro), `/workspace` data, host `/proc` stats | scratch in `/workspace` | none | Docker container + exact-argv allowlist |
| Linux Docker **MONITOR + DIAG** | above + fixed-argv diagnostics (`journalctl`, `dmesg`, SMART, RAID, samba, docker read-only) | same | none (read-only tools only) | container + exact argv |
| Linux Docker **ACT** | MONITOR (+DIAG) | named app config dirs (ACL) | exact `docker restart <name>` | container + exact argv |
| Linux **no-Docker MONITOR** | journals/syslog via group membership, curated commands, fixed-argv diagnostics | scratch data dir | none (read-only tools only) | rbash PATH jail + exact argv (**LITE**) |
| Windows **MONITOR** | diagnostics exposed by the wrapper allowlist | none (read-only commands) | none | standard account + PowerShell allowlist + firewall IP pin |
| Windows **ACT** | MONITOR | one config dir (`C:\ProgramData\hermes-act\config`) | start/stop listed services | above + narrow service ACEs |
| Windows **ADMIN** | full host | full host | full host | Administrators membership — **root-equivalent** |
| OpenWrt / GL.iNet **rpcd read-only** | ACL-scoped JSON-RPC: system/network/wireless status, hostapd clients, DHCP leases, UCI state, literal files, log ring | none | none | rpcd login + read-only ACL group (no shell) |

## Things that are never granted

- Adding `hermes` to the `docker` group — that is root-equivalent on the host
  (run/exec/cp any container).
- Bare `docker run`, `exec`, `cp`, `system prune` in the privilege allowlist.
  Restart is granted only per exact container name.
- `docker inspect` — it dumps container `Env`, a secrets channel.
- `smartctl` / `mdadm` in the general diagnostics allowlist — they have
  state-changing modes (`-s`, `--add`, `--fail`, `--grow`). They enter only via
  the read-only `SMART_DEVS` / `MD_DEVS` generators.
- Mounting the Docker socket into any container Hermes can reach.
- A broad passwordless privilege rule for a human account. Human root work is
  done once from an interactive session; the only persistent allowlist is the
  confined service account's.

## ACT is real application ownership

On an ACT box, each allowlisted application is effectively controlled by the
agent: it can rewrite that app's config directory and restart the app, so it
controls what the app executes next. If the app is privileged, holds secrets in
its config, or has state corruption would hurt, this is a real pivot surface.
Make the trade deliberately, per host, with the smallest possible config dirs
and restart list.

## Honest limits

- **No-Docker rbash is LITE.** No read-only rootfs, no network namespace. It
  stops accidents and casual escalation, not a determined attacker.
- **Windows MONITOR/ACT has no sandbox.** The local account can read anything
  the filesystem ACLs allow. The boundary is the read-only command allowlist
  (and, for ACT, one config directory).
- **OpenWrt rpcd is not a sandbox, and read-only is not secret-free.** The ACL
  is the boundary; wireless config and wireless-status calls can reveal the
  Wi-Fi PSK. Keep the `/ubus` endpoint LAN-only and grant no write group.
- **`/workspace` is an uncapped host bind mount.** `/srv/hermes/data` is
  persistent; bind mounts cannot be size-capped by Docker. A runaway command can
  fill the host filesystem. Put `/srv/hermes` on its own filesystem or a sized
  loopback file on tight hosts.
- **Fail-closed means fail-closed.** If the sandbox container stops, all Hermes
  sessions fail (expected behaviour; `--restart unless-stopped` covers reboots).
- **Mutable base images re-create the sandbox.** Auto-updaters that pull
  `python:3.12-slim` will recreate the container unexpectedly. Pin `IMAGE` by
  digest or exclude the workspace container from image auto-updaters.
- **Audit visibility goes both ways.** sshd logs read-back is possible because
  the container can read `/var/log`; that is intentional audit visibility, not a
  leak channel at these permission levels.

## Recommended hygiene

- One dedicated SSH key per target host; keep the private key only on the
  Hermes host.
- Use the host-bound deploy pattern (see `operations.md`): embed the host's
  public key and expected hostname in a one-shot deploy script, abort on
  mismatch. `HERMES_PUBKEY` is mandatory — the setup scripts have no
  working-directory key fallback.
- Pin the sandbox image digest; re-run setup after container-image or hardware
  changes.
- Remove the staged package directory from the target after deployment.
- Verify from both sides: on-host verify script + a Hermes-side SSH probe.

## Windows-specific cautions

- OpenSSH sessions are **network logons** (`NT AUTHORITY\NETWORK`), not
  interactive logons. SCM, WMI and COM are denied for standard users; adding
  Distributed COM Users does not help. Do not design diagnostics around
  `Get-Service`/`Get-CimInstance`.
- Inbound RDP may stay open on the LAN unless separately scoped — check it.
- ADMIN tier is root-equivalent: treat the account key like a root password.
