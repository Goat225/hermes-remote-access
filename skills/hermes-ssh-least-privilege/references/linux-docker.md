# Linux Docker — MONITOR and ACT

Repo scripts: `scripts/linux/hermes_access_setup.sh`,
`hermes_verify.sh`, `hermes_rollback.sh`. Full guide:
`docs/linux-docker.md`.

## What it builds

- dedicated key-only account (uid/gid 3720), session pinned to a wrapper via
  sshd `ForceCommand`
- persistent Docker container `hermes-ws`: read-only rootfs, no capabilities,
  no network, memory/CPU/PID caps, no Docker socket
- mounts define visibility: system logs read-only, scratch workspace read-write,
  optional named app config dirs (ACT) with ACLs, optional read-only log dirs
- host actions only by exact command allowlist: named container restarts (ACT)
  and fixed read-only diagnostics

## Options (environment variables)

- `HERMES_PUBKEY` required; `HERMES_UID` / `HERMES_GID` default 3720
- `ACT_TIER=1`, `RESTART_ALLOW`, `CONFIG_DIRS` (dirs must exist, unique basenames)
- diagnostics: `DIAG_ALLOW`, `SMART_DEVS`, `MD_DEVS`, `DOCKER_READ=1`,
  `DOCKER_LOGS`, `DOCKER_LOG_TAIL`, `RO_DIRS`
- `IMAGE` (pin by digest), `WS` (container name), `HERMES_ACCESS_HOME` (target account home, default `/srv/hermes`)

Read-only diagnostics are fixed-argv only. `smartctl` / `mdadm` enter only via
their generators, never the general allowlist.

## Pitfalls that actually bite

- **Exact string contract.** A trailing space, extra flag, pipe, or chained
  command falls to the jailed branch where the tool is absent — it reads as
  “not found”, not as a permission error. Send the granted string verbatim and
  filter output locally.
- **A diagnostic command that says “not found” means the grant is not deployed
  or the string drifted.** Compare against the target's verify output; never
  copy an absolute path from another host.
- **Do not pipe the sshd config check into `grep -q` under pipefail** — early
  exit can signal the daemon and turn a passing check into a failure.
- **Socket-activated sshd hosts**: the privilege-separation run dir may be
  missing; recreate it before validating config. Reloading can briefly collide
  with the socket unit — verify the new config from outside after reload.
- **End generated sshd drop-ins with a `Match all` terminator** and assert the
  effective config in both directions (managed user has ForceCommand; root view
  still has its subsystem).
- **Container mount hygiene:** duplicate mount destinations fail container
  create; bind config directories, never single files; GIDs for log access come
  from the host's group database at deploy time.
- **Host proc facts leak into the jail** (CPU, load, memory, disk stats);
  process tables and process IO do not. Network namespace is empty — never read
  its emptiness as “no connections”.
- **Docker engine restart desync:** a container can end up running with no
  containerd task; host-side diagnostics still work but every jailed command
  fails. Remove the container and re-run setup; scratch data survives.
- **Disk health:** NVMe controllers reported by device scans must be expanded
  to namespace block devices; judge `smartctl` by its output text (some drives
  exit non-zero with valid data). Never pass an empty `auto` device list.
- **Frozen grants:** a new container needs a setup re-run before its logs are
  granted; a new disk needs a re-run for SMART coverage.
- **ACT is real ownership** of the named app config and lifecycle. Use the
  smallest config dirs and restart names.

## Verify

```bash
bash scripts/linux/hermes_verify.sh         # exit 0 = pass
bash scripts/linux/hermes_rollback.sh       # remove credential first
```
