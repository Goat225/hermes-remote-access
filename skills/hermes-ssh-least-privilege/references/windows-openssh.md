# Windows 11 — MONITOR, ACT, ADMIN over OpenSSH

Repo scripts: `scripts/windows/`. Full guide: `docs/windows-openssh.md`.
Acceptance sweeps: `tests/windows_verify*.sh`.

**There is no sandbox on Windows.** The boundary is a standard local account,
a PowerShell command allowlist enforced by sshd `ForceCommand`, and a firewall
rule pinned to the Hermes client address. Say this out loud before deploying.

## Deploy (all parameters are mandatory)

```powershell
.\10-deploy-monitor.ps1 -ExpectedHostname '<host>' -HermesClientIp '<ip>' -HermesPubKey '<key>'
.\20-verify.ps1 -ExpectedHostname '<host>' -HermesClientIp '<ip>'
.\20-deploy-act.ps1 -ExpectedHostname '<host>'
.\30-deploy-admin.ps1 -ExpectedHostname '<host>'
```

Hermes side (env: `HOST`, `USERNAME`, `KEY`, `EXPECT_HOST`):

```bash
bash tests/windows_verify.sh
bash tests/windows_verify_act.sh
bash tests/windows_verify_admin.sh
```

## Deploy order (fail-closed)

OpenSSH feature → host key with strict owner/ACL → wrapper + managed key file →
hardened sshd config validated then installed → OpenSSH data-dir ACLs →
firewall scoped to client IP → start service → **standard account created last**
→ account read/execute grants. Never create the account before hardening.

**Pending-reboot gate:** before the feature install, `10-deploy-monitor.ps1` checks
the registry markers (CBS `RebootPending` / `RebootInProgress` / `PackagesPending`,
WindowsUpdate `Auto Update\RebootRequired`, Session Manager
`PendingFileRenameOperations`). A pending Windows Update / servicing reboot makes
`Add-WindowsCapability` fail; when detected the script prints the markers and
prompts `Continue anyway? [y/N]` (anything but `y` aborts) — reboot first. Pass
`-AllowPendingReboot` for non-interactive runs. `00-discover.ps1` reports the
markers read-only.

## Pitfalls

- **`Add-WindowsCapability` fails while a Windows Update reboot is pending.**
  Reboot the host and re-run `10-deploy-monitor.ps1`; the script preflights the
  registry markers and prompts before starting (see Deploy order).
- **Service dies with SCM 1067 / event 7034 and no OpenSSH log** → host-key
  permissions. The key must be owned by SYSTEM or Administrators with only
  those two access entries; an admin who generated the key gets an explicit
  entry that must be removed. Replace the whole access list and set the owner.
- **`C:\ProgramData\ssh` and its `logs` directory** must not grant write to
  anyone beyond SYSTEM/Administrators; recreate `logs` from an elevated session
  if the service fails before logging.
- **OpenSSH local logons are network logons.** Service Control Manager, WMI
  and COM are denied for standard accounts; adding the COM-users group does not
  help. Diagnostics must use registry, .NET, `netstat`, `schtasks`, `netsh`,
  counter APIs, and event-log queries. Ship/run `selftest` first when a command
  exits 4.
- **Event logs:** count-bounded queries silently truncate long windows. Use the
  time-bounded `events <log> <hours>` / `errors <log> <hours>` commands; never
  enumerate a 48-hour Security window — it is server-side filtered to failure
  IDs. Security audit failures are informational level; detect them with the
  audit-failure keyword flag, not by level.
- **`TickCount64` is absent in Windows PowerShell 5.1** (silently null). Read
  boot time from the Kernel-General event, or use the wrapping 32-bit counter.
- **Registry ProductName lies** on Windows 11 (“Windows 10 Pro”); use the build
  number.
- **Scheduled tasks emit one CSV row per trigger**; dedupe by task name plus
  next-run. Do not slice fixed-width table output — parse with a regex.
- **PowerShell files must be pure ASCII** — Windows PowerShell 5.1 reads
  BOM-less files as legacy ANSI and mangles Unicode punctuation into parse
  errors. Parse-check every script before an elevated run.
- **Encoded commands over SSH can lose the first line** — write exact results to
  a file and read it back.
- **GUI work cannot run in the SSH session.** Use an interactive scheduled task
  in the console session and read screenshots/files back — see
  `docs/windows-gui-automation.md` (ADMIN tier only).
- **Snapshot-reverted VMs regenerate host keys** — re-pin the fingerprint
  before trusting the first connection.
- **ACT** appends narrow service-control grants and one `.txt` config dir to
  the existing account; **ADMIN** removes the wrapper and adds Administrators.
  Returning from ADMIN to MONITOR requires the admin rollback script — the
  monitor deploy alone does not remove Administrators membership.
