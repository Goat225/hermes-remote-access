# Changelog

All notable changes to this project are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions use SemVer.

## [Unreleased]

### Fixed

- Proxmox VE token docs: `privsep=1` effective permissions are the intersection
  of user and token ACLs — `PVEAuditor` must be granted to both the user and
  the token (a token-only ACL yields zero effective permissions). Updated the
  `docs/proxmox.md` example, the API-reference and skill-reference header
  syntax (`Authorization: PVEAPIToken=...`), and the skill reference.

## [1.1.0] — 2026-12-18

### Added

- **Windows pending-reboot preflight.** `Add-WindowsCapability` for
  `OpenSSH.Server` fails while a Windows Update / servicing reboot is pending, so
  `10-deploy-monitor.ps1` now checks the standard registry markers before step 1 —
  CBS `RebootPending` / `RebootInProgress` / `PackagesPending`, WindowsUpdate
  `Auto Update\RebootRequired`, Session Manager `PendingFileRenameOperations` —
  prints what it found, explains a reboot is needed, and prompts
  `Continue anyway? [y/N]` (anything but `y` aborts). `-AllowPendingReboot` skips
  the prompt for non-interactive runs; the `Add-WindowsCapability` failure message
  now points at pending reboots too.
- `00-discover.ps1` reports the same pending-reboot markers read-only.

### Docs

- `docs/windows-openssh.md` and the skill reference `windows-openssh.md`: preconditions,
  deploy-order note, operation notes and a pitfall entry for the pending-reboot case.
- Skill `hermes-ssh-least-privilege` version 2.2.0.

## [1.0.4] — 2026-12-18

New access path contributed by @Goat225, plus review fixes.

### Added

- **OpenWrt / GL.iNet read-only rpcd/ubus access** — a no-shell, read-only API
  account on the appliance's own `rpcd` layer, complementing the dropbear key:
  - guide `docs/openwrt-rpcd-ubus-ro.md` (ACL + login setup, jsonfilter
    validation, sysupgrade persistence, rollback)
  - minimal read-only ACL template `scripts/openwrt/hermes-readonly.acl.json`
    (no write group, no `file.exec`)
  - stdlib JSON-RPC client `scripts/openwrt/ubus-readonly-client.py` with a
    non-mutating `selftest` acceptance gate
  - skill reference `references/openwrt-rpcd-ubus.md`
- Field notes from GL-BE9300 firmware 4.10.3: `log.read` needs
  `"stream": false`; denials arrive as JSON-RPC `-32002` *or* ubus status `6`;
  literal ACL paths; silent dead ACL entries; `load` is ×65536 fixed-point;
  mixed bytes/KB units; `iwinfo` unreliable on this build.
- Mock-server test for the client (`tests/ubus_client_test.py`): explicit
  denials (status 6 / −32002) pass, a permissive ACL (status 3/4) fails, an
  empty log ring fails.

### Fixed

- Client usage/env errors now exit `2` as documented (previously exited `1`,
  indistinguishable from a failed check); `logs`/`call` bad arguments produce a
  clean error instead of a raw traceback.
- `selftest` also fails on an empty log ring (`{"log": []}` is a non-empty
  payload but not a real read).

### Docs

- Corrected the package-manager note: `opkg` through 24.10, `apk` from
  snapshot/25.12+ (was "24.10+").
- Documented that the `/ubus` password crosses the LAN in cleartext over plain
  HTTP — prefer the HTTPS LuCI port (GL.iNet 4.x `:8443`).

### Tests

- Mock test 3/3; harness totals unchanged: Docker 130/0, no-Docker 38/0.

## [1.0.3] — 2026-12-15

Follow-up to v1.0.2.

### Fixed

- Corrected the OpenSSH pubkey validator to accept FIDO security-key types
  (`sk-ssh-ed25519@openssh.com`, `sk-ecdsa-sha2-nistp*@openssh.com`) and reject
  multi-line keys; both Linux setup scripts now share one validator.
- Docker setup now validates `HERMES_PUBKEY` format instead of only checking
  that it is non-empty.

### Tests

- Added pubkey validator accept/reject checks and a Docker invalid-key abort
  test; harness totals Docker 130/0, no-Docker 38/0.

## [1.0.2] — 2026-12-15

Follow-up to the v1.0.1 review fixes.

### Fixed

- Made `HERMES_PUBKEY` mandatory: removed the `./hermes.pub` working-directory
  fallback; setup now aborts with a clear error when the key is missing.
- Updated documented harness assertion counts (Docker 123, no-Docker 38).

### Changed

- Skill version bumped to 2.0.1.

### Tests

- Added regression checks that a stray `./hermes.pub` in the working directory
  does not satisfy setup (Docker 123/0, no-Docker 38/0).

## [1.0.1] — 2026-12-15

Review-fix release.

### Fixed

- Corrected copy-paste quick starts in README, Linux Docker, Linux no-Docker,
  Proxmox, and operations: stage the public key on the target, `cd` into the
  staged repo, and use the real `/root/hermes-<host>.pub` path.
- Removed untested Windows 10 claims; docs and skill now state Windows 11 only,
  matching the installer gate.
- Renamed the target-account env var `HERMES_HOME` → `HERMES_ACCESS_HOME` so an
  exported Hermes Agent `HERMES_HOME` cannot redirect the account home; verify
  and rollback still read legacy manifests.

### Changed

- Skill description shortened to 51 characters; license metadata aligned to
  MIT + Commons Clause.
- Install instructions now start with deterministic clone + `hermes skills
  install`; `tap add` is optional.

### Tests

- Added ambient-`HERMES_HOME` regression checks and manifest assertions;
  harness totals Docker 122/0, no-Docker 37/0.

## [1.0.0] — 2026-12-14

Initial public release.

### Added

- Linux Docker tier: `scripts/linux/hermes_access_setup.sh` (MONITOR), ACT mode
  (named config dirs + exact per-container restarts), diagnostics grants
  (`DIAG_ALLOW`, `SMART_DEVS`, `MD_DEVS`, `DOCKER_READ`, `DOCKER_LOGS`,
  `RO_DIRS`), verify/rollback scripts, and the stub test harness.
- Linux no-Docker tier: `scripts/linux/hermes_access_setup_nodocker.sh` with
  rbash PATH jail, DIAG fixes, verify/rollback scripts and the 35-assertion
  harness.
- Windows tier: `scripts/windows/` — MONITOR (standard account + ForceCommand
  PowerShell allowlist + source-pinned firewall), ACT (SCM/service SDDL grants +
  one config dir), ADMIN (wrapper off + Administrators), plus Hermes-side
  acceptance sweeps in `tests/windows_verify*.sh`.
- Proxmox VE / PBS guide with no-Docker SSH jail settings and read-only API
  token setup; API endpoint/UPID/pagination reference.
- OpenWrt/dropbear appliance guide; Windows GUI automation guide.
- Documentation set: architecture, threat model, platform guides, operations,
  troubleshooting.
- Hermes skill `skills/hermes-ssh-least-privilege/` (generic playbook +
  references) and tap-compatible repository layout.
- License: MIT + Commons Clause.
