# Windows 11 — confined SSH access over OpenSSH Server

MONITOR-tier equivalent of the Linux jail for a Windows host. There is **no
sandbox** (no read-only rootfs, no network namespace): the boundary is a
standard local account, a `ForceCommand` PowerShell allowlist, and a
source-IP-pinned firewall rule. Say that plainly to whoever approves the deploy.

Three tiers: **MONITOR** (default, read-only), **ACT** (additive: named service
restarts + one writable config dir), **ADMIN** (root-equivalent; test only).

## Package

| File | Purpose |
|---|---|
| `00-discover.ps1` | read-only inventory (edition/build, capability, users, network, firewall) |
| `10-deploy-monitor.ps1` | idempotent fail-closed MONITOR deploy (elevated) — requires `-ExpectedHostname -HermesClientIp -HermesPubKey` |
| `20-verify.ps1` | on-host checks (elevated) — requires `-ExpectedHostname -HermesClientIp` |
| `hermes-shell.ps1` | MONITOR ForceCommand allowlist wrapper |
| `20-deploy-act.ps1` | additive ACT tier: SCM/service SDDL grants + config dir + ACT wrapper (−ExpectedHostname) |
| `20-rollback-act.ps1` | restore SDDLs from backup, reinstall MONITOR wrapper |
| `hermes-shell-act.ps1` | MONITOR commands + `act list/restart/config-*` |
| `30-deploy-admin.ps1` | full-admin tier: removes ForceCommand, adds Administrators (−ExpectedHostname) |
| `30-rollback-admin.ps1` | restore pre-admin config, remove Administrators membership |

Hermes-side sweeps: `tests/windows_verify.sh` (identity, each command, negative
control, interactive banner, sftp blocked); `tests/windows_verify_act.sh` adds
ACT checks; `tests/windows_verify_admin.sh` proves the elevated token. All
three are parameterized by `HOST`, `USERNAME`, `KEY`, `EXPECT_HOST`.

## Preconditions

- Windows 11 with the `OpenSSH.Server` optional capability available (needs
  Windows Update access to install if absent)
- **no pending Windows Update / servicing reboot** — the capability install fails
  while a reboot is pending; `10-deploy-monitor.ps1` checks the registry markers at
  start and prompts before continuing (see Deploy order)
- an elevated PowerShell session on the host
- the Windows host's network name and the **Hermes client IP** (the source
  address the host will accept SSH from)
- a dedicated ed25519 key generated on the Hermes host:

```bash
ssh-keygen -t ed25519 -N '' -C "hermes@<hermes-host>" -f ~/.ssh/hermes-<winhost>
```

- no `pwsh` needed on the Hermes host; scripts are pure ASCII and designed for
  Windows PowerShell 5.1

## Deploy order (fail-closed)

1. Preconditions: hostname matches `-ExpectedHostname`, Windows 11, public-key
   shape, and the pending-reboot check.
2. Install `OpenSSH.Server` capability if missing — `Add-WindowsCapability` fails
   while a Windows Update / servicing reboot is pending. The script preflights the
   registry markers first (CBS `RebootPending` / `RebootInProgress` /
   `PackagesPending`, `WindowsUpdate\Auto Update\RebootRequired`, Session Manager
   `PendingFileRenameOperations`); if any is present it prints them, says a reboot is
   needed, and prompts `Continue anyway? [y/N]` — default aborts. Pass
   `-AllowPendingReboot` to skip the prompt for non-interactive runs;
   `00-discover.ps1` reports the same markers read-only.
3. Generate the ed25519 host key if absent, then pin owner/ACL (see below).
4. Install `hermes-shell.ps1` + the managed key file under
   `C:\ProgramData\hermes` (SYSTEM/Administrators at this point; account ACE
   later).
5. Write `sshd_config`, validate with `sshd.exe -t`, then install.
6. Repair `C:\ProgramData\ssh` + `logs` ACLs.
7. Disable stock OpenSSH inbound rules; add one 22/tcp rule scoped to
   `-HermesClientIp`.
8. Start `sshd`, wait for the `:22` listener.
9. Create the standard local user **last** (never Administrators), add Event Log
   Readers + Performance Monitor Users, then grant the account read+execute on
   the wrapper/key file and set the file owner.
10. Print service state plus host-key and deployed-key fingerprints.

```powershell
# elevated, from the copied script directory
powershell -ExecutionPolicy Bypass -File .\10-deploy-monitor.ps1 `
  -ExpectedHostname '<WINDOWS_HOST>' `
  -HermesClientIp '<HERMES_CLIENT_IP>' `
  -HermesPubKey '<contents of ~/.ssh/hermes-<winhost>.pub>'
powershell -ExecutionPolicy Bypass -File .\20-verify.ps1 `
  -ExpectedHostname '<WINDOWS_HOST>' -HermesClientIp '<HERMES_CLIENT_IP>'
```

Re-running is safe: it rewrites the managed config and resets the managed key
file to the supplied key.

## sshd_config template

```
Port 22
ListenAddress 0.0.0.0
HostKey C:/ProgramData/ssh/ssh_host_ed25519_key
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AuthenticationMethods publickey
AllowUsers hermes
AllowTcpForwarding no
AllowAgentForwarding no
AllowStreamLocalForwarding no
X11Forwarding no
PermitTunnel no
PermitUserEnvironment no
LogLevel VERBOSE

Match User hermes
    AuthorizedKeysFile C:/ProgramData/hermes/authorized_keys
    ForceCommand C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\ProgramData\hermes\hermes-shell.ps1
Match all
```

Omit the sftp subsystem to disable file transfer. `sshd -T` does not expand a
`Match User` ForceCommand — assert it from the config file.

## Host key ACL — the expensive lesson

Symptom: `Start-Service sshd` fails; `sc.exe queryex sshd` shows
`WIN32_EXIT_CODE 1067`; System log 7034; the OpenSSH operational log is empty;
`sshd -d` works (debug skips service-path checks), which misleads.

Make the service log its own fatal (registry edit; restore afterwards):

```powershell
$key  = 'HKLM:\SYSTEM\CurrentControlSet\Services\sshd'
$orig = (Get-ItemProperty $key).ImagePath
Set-ItemProperty $key -Name ImagePath -Value '"C:\Windows\System32\OpenSSH\sshd.exe" -E C:\ProgramData\ssh\logs\svc.log'
sc.exe start sshd; Start-Sleep 2; sc.exe queryex sshd
Get-Content C:\ProgramData\ssh\logs\svc.log -Tail 40
Set-ItemProperty $key -Name ImagePath -Value $orig
```

Typical output: `Permissions for '...ssh_host_ed25519_key' are too open` /
`no hostkeys available -- exiting`. Two causes: the host key is owned by the
admin who ran `ssh-keygen` (not SYSTEM/Administrators), and `ssh-keygen` stamped
an explicit ACE for that admin. Inheritance removal does not remove an explicit
ACE.

Fix by replacing the DACL wholesale and giving ownership to SYSTEM:

```powershell
$sidSystem = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-18'
$sidAdmins = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-544'
$fs = New-Object System.Security.AccessControl.FileSecurity
$fs.SetAccessRuleProtection($true, $false)
$fs.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidSystem, 'FullControl', 'Allow')))
$fs.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidAdmins, 'FullControl', 'Allow')))
Set-Acl -Path $hostKeyPath -AclObject $fs
icacls $hostKeyPath /setowner 'NT AUTHORITY\SYSTEM'
```

Read the ACL back and abort if the owner or any ACE is outside
SYSTEM/Administrators, or if `sshd -t` fails. A non-strict key can be deleted
and regenerated at deploy time.

### OpenSSH data-directory ACLs

Win32-OpenSSH 9.4+ refuses to start when `C:\ProgramData\ssh` or its `logs`
subfolder grants write to a non-SYSTEM/Administrators principal, or when `logs`
was created from an interactive admin session. Recreate and pin:

```powershell
Remove-Item -Recurse -Force C:\ProgramData\ssh\logs -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path C:\ProgramData\ssh\logs | Out-Null
foreach ($d in @('C:\ProgramData\ssh','C:\ProgramData\ssh\logs')) {
  icacls $d /reset
  icacls $d /inheritance:r
  icacls $d /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F' 'NT AUTHORITY\Authenticated Users:(OI)(CI)RX'
}
```

## Network-logon limitation (why WMI/SCM fail in MONITOR)

OpenSSH local-account logons are **network logons** (`NT AUTHORITY\NETWORK`, no
`INTERACTIVE`). SCM, WMI and COM ACLs assume interactive users, so a plain
standard account gets `Access denied` from `Get-Service`, every
`Get-CimInstance`, `Get-Net*`, `Get-Volume`, `Get-HotFix`, `Get-ScheduledTask`,
and the Windows Update COM session. Adding the account to Distributed COM Users
does not change it.

Implement diagnostics without WMI/SCM/COM:

| Command | Implementation |
|---|---|
| sysinfo | registry `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion`, CPU key, `[Environment]::ProcessorCount`, `ComputerInfo` for RAM |
| uptime | Kernel-General event 12 (System log) for boot time; `[Environment]::TickCount` (int32) fallback — `TickCount64` does not exist in Windows PowerShell 5.1 |
| disk / volumes | `[System.IO.DriveInfo]::GetDrives()` |
| services | registry `HKLM\SYSTEM\CurrentControlSet\Services` (filter Type band 0x30) + optional `tasklist /svc` |
| net | `[System.Net.NetworkInformation.NetworkInterface]` + NetworkList registry profiles |
| net-listen | `netstat -ano`, filter LISTENING |
| perf | `Get-Counter` (PDH works under network logon) |
| updates / hotfix | registry Uninstall KB entries; Update COM best-effort with fallback |
| tasks | `schtasks /query /fo CSV /nh` |
| firewall | `netsh advfirewall show allprofiles` |

`tasklist /svc` and Update COM are typically denied: service State can be blank
and updates fall back to the registry. Ship/run `selftest` — it probes each
primitive and prints PASS/FAIL with the error.

## Allowlist (exact strings)

```
identity
sysinfo
uptime
disk
volumes
services
processes
eventlog system|application|security <1-1000>
events <log> <hours>        # time-bounded summary, hours 1-168 (system/application/security)
errors <log> <hours>        # Error/Critical + audit-failure rows, hours 1-168
net
net-listen
perf
updates
hotfix
tasks
firewall
```

Send argv **verbatim**. `eventlog system 100` works; `eventlog system 100 |
findstr x` falls to the deny branch (exit 3). Exact-string allowlist, exit 3 on
deny, exit 4 on execution error, empty command prints help, no
`Invoke-Expression`, no raw passthrough.

## Event logs and scheduled tasks

`eventlog <log> <N>` is a MaxEvents query, not a time window: 1,000 events
covers roughly 40–48 h of System but only ~3 h of Security. Use the implemented
time-bounded commands built on `Get-WinEvent -FilterHashtable @{LogName=$log;
StartTime=(Get-Date).AddHours(-$h)}`:

- `events <log> <hours>` — summary over a true window: total, levels, top IDs,
  first/last span.
- `errors <log> <hours>` — Error/Critical rows; Security also audit failures.

**Do not enumerate a 48 h Security window** — a StartTime pull exceeded 300 s
on a busy log and left a runaway PowerShell. Security queries are server-side
filtered to failure IDs (4625/4771/4772/4776/4740/1102/4719) plus Level=Error.
Security audit failures are Level=Information: detect with
`StandardEventKeywords.AuditFailure` (`0x0010000000000000`), not by Level.

Parsing:
- Never fixed-width-slice `Format-Table` output; regex from the timestamp.
- Provider vs message: split the tail on 2+ spaces; when the provider is the
  longest value the separator can be one space.
- `schtasks /query /fo CSV` emits one row per **trigger**, not per task — dedupe
  by (TaskName, NextRun). `N/A` means logon/event/idle trigger and can still fire.
- Report Critical/Error; count Warning separately. Common benign VM noise:
  firewall 2042 boot "Config Read Failed", SCM 7023 MapBroker termination,
  Defrag 264 retrim `0x80070001` on virtual disks.
- 1,000 events of Security is hours, not days.

## ACT tier (additive)

| Grant | Mechanism | Scope |
|---|---|---|
| SCM read | ACE `(A;;CCLC;;;<hermes-SID>)` on `scmanager` | connect + enumerate only |
| Service restart | ACE `(A;;LCRPWP;;;<hermes-SID>)` per allowlisted service | query/start/stop only |
| Config write | NTFS Modify on `C:\ProgramData\hermes-act\config` | `.txt` keys only; wrapper regex `[a-z0-9-]{1,32}` / `[A-Za-z0-9 ._-]{0,200}` |
| ACT commands | `hermes-shell-act.ps1` over the same `ForceCommand` path | adds `act list`, `act restart <svc>`, `act config-list/read/write` |

Deploy (elevated, after MONITOR):

```powershell
powershell -ExecutionPolicy Bypass -File .\20-deploy-act.ps1 -ExpectedHostname '<WINDOWS_HOST>'
```

Guardrails:
- Back up the SCM + every service SDDL to
  `C:\ProgramData\hermes\act-sddl-backup-<stamp>.json` before changing it; refuse
  a string that does not start `D:` or has unbalanced parentheses; re-read
  `sc sdshow` and abort if the SID/rights are absent; restore backup on failure.
- Windows canonicalises SDDL on set — verify by SID + right letters, not string
  equality.
- Delete any existing ACE for the SID before inserting (idempotent).
- Rights map: SCM `CC`=connect, `LC`=enumerate; service `LC`=query status,
  `RP`=start, `WP`=stop. Never grant `DC`/`WD` (config change/delete).
- `sc.exe query` output is localised — on non-English Windows use a
  language-neutral status probe.

Rollback: `20-rollback-act.ps1` restores SDDLs, asserts the ACEs are gone,
reinstalls the MONITOR wrapper, removes the config directory.

## ADMIN tier (root-equivalent — test/provisioning only)

`30-deploy-admin.ps1 -ExpectedHostname <name>`:

- rewrites `sshd_config` without the `ForceCommand` for `hermes` (key-only auth,
  AllowUsers, forwarding-off stay)
- adds `hermes` to `BUILTIN\Administrators`
- validates with `sshd -t` and checks the wrapper path is gone; reverts config +
  membership if the service does not return
- writes `C:\ProgramData\hermes\admin-deploy.json`

On this design a local admin's SSH session is still a network logon but carries
an **elevated token** (`High Mandatory Level`, Administrators enabled):
`tasklist /svc`, Update COM, WMI, writes under `C:\Program Files`, and HKLM
writes succeed. Probe before assuming `LocalAccountTokenFilterPolicy=1` is
needed — it was not needed here, and that policy is a machine-wide UAC
relaxation.

Rollback: `30-rollback-admin.ps1` removes Administrators membership
unconditionally and verifies removal, restores pre-admin `sshd_config`,
restarts sshd. Re-running `10-deploy-monitor.ps1` restores the wrapper but does
**not** remove Administrators membership.

## Hermes-side setup

1. Pin the host key: compare `ssh-keyscan`/`ssh-keygen -lf` against the
   fingerprint printed by `10-deploy-monitor.ps1`, then add to `known_hosts`.
2. Add an ssh alias with `User hermes`, `IdentityFile ~/.ssh/hermes-<winhost>`,
   `IdentitiesOnly yes`, `BatchMode yes`, `StrictHostKeyChecking yes`.
3. Run the sweep:

```bash
HOST=<windows-host> KEY=~/.ssh/hermes-<winhost> EXPECT_HOST=<windows-host> \
  bash tests/windows_verify.sh
# after ACT:
HOST=<windows-host> KEY=~/.ssh/hermes-<winhost> EXPECT_HOST=<windows-host> \
  bash tests/windows_verify_act.sh
# after ADMIN:
HOST=<windows-host> KEY=~/.ssh/hermes-<winhost> EXPECT_HOST=<windows-host> \
  bash tests/windows_verify_admin.sh
```

`Permission denied (publickey)` means wrong identity/ACL, not an outage.

## Rollback (MONITOR)

```powershell
Stop-Service sshd
Set-Service sshd -Disabled
Remove-NetFirewallRule -DisplayName 'Hermes SSH (Hermes client only)'
Remove-LocalUser hermes
Remove-Item -Recurse -Force C:\ProgramData\hermes
# optional: restore pre-deploy sshd_config from C:\ProgramData\ssh\sshd_config.bak-*
# optional: Remove-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
```

## Operation notes

- Reserve the host's address in DHCP; the firewall pins the **client** address
  while sshd/known_hosts pin the target address.
- A pending Windows Update / servicing reboot makes the `OpenSSH.Server` capability
  install fail (typically 0x800f0922 / "restart is pending"). Reboot first, then
  re-run; the deploy script warns and prompts at start (`-AllowPendingReboot` skips
  the prompt for non-interactive runs).
- Stock OpenSSH installs an inbound 22 rule allowing any source — disable every
  inbound `*OpenSSH*` rule and keep only the scoped one.
- Account password is random and discarded; key-only. Reset from an admin
  account if console login is ever needed.
- Windows 11 still reports `ProductName = Windows 10 Pro` in the registry; use
  `CurrentBuild >= 22000` for the real name.
- Snapshot-reverted VMs regenerate SSH host keys — re-pin `known_hosts` and
  compare fingerprints before the first sweep.
- PowerShell scripts must stay **pure ASCII**: Windows PowerShell 5.1 reads
  BOM-less `.ps1` as ANSI/CP1252; a UTF-8 em dash becomes a smart quote and
  breaks parsing far from the real line. Parse-check with
  `[System.Management.Automation.Language.Parser]::ParseFile()` when a Windows
  host is available; Linux needs `pwsh` for that.
- `powershell -EncodedCommand` over SSH can drop/interleave the first line —
  write results to a file and `type` it back when exact fields matter.
- Forget WMI: see `windows-gui-automation.md` for driving a GUI from the
  console session over SSH.
- ADMIN tier: full GUI delivery via an Interactive scheduled task in the
  logged-on user's session is covered in `windows-gui-automation.md`.
