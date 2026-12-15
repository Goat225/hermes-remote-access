# Changelog

All notable changes to this project are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions use SemVer.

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
