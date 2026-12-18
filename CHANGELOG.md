# Changelog

All notable changes to this project are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions use SemVer.

## [Unreleased]

### Added

- OpenWrt / GL.iNet read-only rpcd/ubus access: guide
  (`docs/openwrt-rpcd-ubus-ro.md`), minimal read-only ACL template
  (`scripts/openwrt/hermes-readonly.acl.json`), stdlib JSON-RPC client with a
  non-mutating `selftest` (`scripts/openwrt/ubus-readonly-client.py`), and a
  skill reference (`skills/hermes-ssh-least-privilege/references/openwrt-rpcd-ubus.md`).
  Tested on GL.iNet BE9300 firmware 4.10.3 (OpenWrt 23.05-SNAPSHOT). Includes
  a mock-server test for the client's denial gate (`tests/ubus_client_test.py`).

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
