# Troubleshooting

Share these symptoms before doubting the deployment. Most “outages” are exact
string mismatches, wrong identity, or host-side quirks.

## General

- **Connection error vs jailed error.** A refused/timed-out SSH connection
  means the host is down or the sandbox container is stopped (fail-closed on the
  Docker build). A successful connection that answers “not found” is the jail
  working — your grant or argv is wrong.
- **`command not found` in the jail = grant not deployed or argv drift**, not a
  missing binary on the host. Compare your string byte-for-byte against the
  deploy output / verify script (same flags, same order, same counts). Probe
  before relying on a grant.
- **`Permission denied (publickey)`** usually means wrong identity (wrong
  user/key) or a broken key file ACL — not an outage.
- **Never guess the absolute path of a tool on the target.** The same tool can
  live in `/usr/bin` on one distro and `/usr/sbin` on another; a wrong path
  falls through to the jailed branch and reads as “not found”.

## Linux Docker build

- **Exact argv only.** Trailing spaces, extra flags, pipes or `;` fall to the
  jailed branch and fail there. Redirect full output locally to a file and
  parse it there.
- **`sshd -T … | grep -q` under `set -o pipefail`** → grep's early exit SIGPIPEs
  sshd (rc 141) and a passing check reads as failed. Capture output first.
- **Socket-activated sshd**: `/run/sshd` may not exist; `mkdir -p /run/sshd`
  before every `sshd -t/-T`. `systemctl reload ssh` can collide with
  `ssh.socket` and briefly kill the listener (`Cannot bind any address`);
  verify the new drop-in from outside afterwards.
- **Match block leaks**: on some sshd versions an unterminated `Match` at the end
  of an included drop-in can affect later config. End every generated drop-in
  with `Match all` and assert both directions (`sshd -T -C user=hermes` has
  ForceCommand; `-C user=root` still has its subsystem).
- **`sshd -T` does not expand `Match User`** — check the config file for
  ForceCommand directly.
- **Duplicate `-v` mount destinations** fail at container create — mount config
  directories by parent/basename, not repeated basenames.
- **Single-file bind mounts break** on inode-replacing editors — bind the
  directory.
- **`--group-add` GIDs must be resolved at deploy** (`getent group adm`,
  `systemd-journal`); hardcoded GIDs differ across distros, and log files are
  640 root:group.
- **`docker exec` without `--user` inherits the container user**; the wrapper
  pins `--user 3720:3720` (escaped as `\:` in the privilege file, literal in the
  wrapper argv).
- **Docker engine restart desync** (`Error response from daemon: … BaseFS of
  container <id> is unexpectedly empty`, syslog `Running state but has no
  containerd Task set`): the jail is broken while host-side DIAG still works.
  Fix: `docker rm -f hermes-ws` then re-run setup; `/srv/hermes/data` survives.
  Sibling containers in the same state need `rm -f` too. Exclude the workspace
  container from image auto-updaters / pin `IMAGE` by digest.
- **`/proc` inside the jail**: `cpuinfo`, `loadavg`, `meminfo`, `diskstats`,
  `mdstat`, `pressure/io` are host values (procfs not namespaced);
  `/proc/<pid>/io` is root-only and host PIDs are invisible. `/proc/net/*` is
  **empty** (`--network none`) — never conclude “no connections” from it.
- **`--network none`** means no route to anything, including the host's own
  ports; probe from the control host instead.
- **`/proc/pressure/io avg300`** is a trailing 5-minute average; re-read after a
  few minutes before diagnosing saturation.
- **`smartctl`**: `--scan-open` lists NVMe controllers as char devices
  (`/dev/nvme0`) — expand to namespace block devices; some NVMe drives exit
  non-zero while printing valid data (judge by the output text).
- **`DIAG_ALLOW` rejects `@` and `:`** — a versioned unit name
  (`postgresql@15-main`) cannot be a grant; use the syslog tag (`journalctl -t
  postgres`) or plain `journalctl -u` from the jail PATH.
- **stdin is not forwarded into the jailed branch** (`cat local | ssh … 'cat > f'`
  truncates and writes 0 bytes while exiting 0). Transfer via argv base64 →
  staging file → checksum gate → `cat staging > target`; always read back a
  checksum.
- **Cron runs with `PATH=/usr/bin:/bin`** (no `/usr/sbin`) — export PATH or use
  absolute paths in scripts invoked by cron.
- **`hostname`, `systemctl`, `dpkg -l` inside the jail describe the sandbox**
  (container id), not the host.
- **Rollback order matters**: remove the key line first (works even if Docker is
  down), then container/config/account. `userdel -r` deletes `/srv/hermes` data —
  the rollback script uses plain `userdel`; delete data manually if wanted.

## Linux no-Docker (rbash) build

- **Slash in the command name fails**: `bash`, `bash -s`, `/usr/bin/x` fail with
  `restricted: cannot specify '/' in command names` — use bare whitelisted
  commands; absolute paths are fine as arguments.
- **Redirection fails** (`restricted: cannot redirect output`) — including
  `2>/dev/null`. Pipes to jailed binaries are allowed.
- **No `find`, `awk`, `sed`, `python`, `tar`, `sleep`, `ss`, `ip`, `iw`,
  `tailscale`, `top`, `pidof`** in the locked PATH — widen nothing; use two SSH
  calls separated by a local sleep and sample `/proc` files.
- **`/etc/hermes-access.env` is mode 600 root-only** — a Hermes-side probe
  cannot read its own grant list; assert grants with the on-host verify script
  or probe granted argvs directly.
- **Journald stays volatile** if `/var/log/journal` exists but is empty
  (`Storage=auto`), and RAM-backed logs vanish on reboot — use rsyslog full
  logging for crash capture if forensics matter.
- **Real host group `hermes` with another GID** breaks setup’s pre-existing-group
  check; pass the right `HERMES_GID` or use the harness getent stub.

## Windows build

- **`sshd` service fails with SCM 1067 / System log 7034 and no OpenSSH log** →
  host-key permissions or `C:\ProgramData\ssh` ACLs (see
  `windows-openssh.md`). `sshd -d` working is misleading.
- **`icacls` cannot resolve an account that does not exist yet**; create the
  account after config, then apply ACEs; re-read and abort if not strict. A
  PowerShell variable referenced before assignment silently expands empty and
  turns a grant into `":F"`.
- **Network-logon token**: `Get-Service`, `Get-CimInstance`, `Get-Net*`,
  `Get-Volume`, `Get-HotFix`, `Get-ScheduledTask` are denied in MONITOR; use
  registry, .NET, `netstat`, `schtasks`, `netsh`, `Get-Counter`, `Get-WinEvent`.
  Run `selftest` first when a command returns rc=4.
- **`Get-NetFirewallRule -DisplayName X -Direction Inbound`** is a
  parameter-set error on Windows 11 — pipe through
  `Where-Object { $_.Direction -eq 'Inbound' }` instead.
- **Event queries need time bounds, not counts**: `eventlog <log> <N>` is
  capped at 1,000 events (hides long windows); use `events <log> <hours>` /
  `errors <log> <hours>`. Never enumerate a 48 h Security window — filter
  server-side. Security audit failures are Level=Information: detect with
  `StandardEventKeywords.AuditFailure` (`0x0010000000000000`).
- **Registry `ProductName` says Windows 10 Pro** on Windows 11; derive from
  `CurrentBuild >= 22000`.
- **`TickCount64` does not exist in Windows PowerShell 5.1** — silently `$null`.
  Use Kernel-General event 12 or `[Environment]::TickCount` (wraps at 49.7 d).
- **`schtasks` emits one row per trigger** (dedupe by TaskName+NextRun; `N/A`
  can still fire). Do not fixed-width-slice `Format-Table`; regex from
  timestamps.
- **`powershell -EncodedCommand` over SSH can drop/interleave the first line** —
  write results to a file and `type` it back when exact fields matter.
- **PowerShell scripts must be pure ASCII** (BOM-less UTF-8 is read as CP1252 by
  Windows PowerShell 5.1; em dashes/curly quotes break parsing). Add a
  non-ASCII check to the parse gate.
- **Snapshot-reverted VMs regenerate host keys** — re-pin `known_hosts`
  (compare fingerprints) before the first sweep.
- **Rollback from ADMIN requires removing Administrators membership** —
  reinstalling the MONITOR wrapper does not remove it.
- **GUI apps cannot be driven from an SSH session** (session 0) — use an
  Interactive scheduled task in the console session; see
  `windows-gui-automation.md`.
- **RDP 3389 may remain open on the LAN** unless separately scoped.

## Proxmox

- **`namespace not found` from PBS** = backing datastore unreachable/unreadable
  (not a namespace config error when no namespace exists). Check `EHOSTDOWN`,
  `No such device`, CIFS timeouts, and host reachability.
- **Token-only ACL gives empty effective permissions on PBS** — grant the role
  to both token and user.
- **`pveum acl modify --users` rejects token ids** — use `--tokens`.
- **`/cluster/tasks` default window is short and rejects `limit`** — walk
  `/nodes/{node}/tasks?limit=&since=` for history.
- **PVE vs PBS UPID field layouts differ** (worker type index 5 vs 6).
- **Read-only tokens cannot enumerate remotes** — ask the owner to run
  `proxmox-backup-manager remote list`.

## OpenWrt / dropbear

- **A key line with an unsupported OpenSSH option is silently ignored** — use
  only dropbear-supported options; no `from=`.
- **`ssh-copy-id` writes the wrong path** — edit
  `/etc/dropbear/authorized_keys` directly (backup first).
- **`/etc` survives sysupgrade**; a factory reset does not.

### OpenWrt rpcd / ubus read-only account

- **`session.login` status 6** — login section, credential, or read group is
  wrong/missing (not a path-scope denial).
- **`log read` returns status 0 and an empty payload** unless `"stream": false`
  is passed (the `/ubus` JSON bridge cannot stream).
- **Malformed ACL JSON loads nothing while login still succeeds** — validate
  with `jsonfilter` before `rpcd restart`.
- **Denials come in two shapes** — JSON-RPC `-32002` (object/method) or ubus
  status `6` inside a successful result (path/config).
- **ACL paths are literal and method-gated** — `["read"]` on a path does not
  grant `file stat`.
- **Dead ACL entries are silent** — verify method names with `ubus -v list`;
  `hostapd.* get_config` returns status 3 on GL.iNet 4.10.3.

## Skill install notes

The Hermes skill in this repo is the operator playbook; the actual scripts live
at the repository root and must be cloned (`git clone … ~/hermes-remote-access`)
before use. If Hermes blocks an install with “dangerous verdict”, do not bypass
blindly: inspect the finding, and prefer pointing `skills.external_dirs` at the
cloned repo or installing with `--force` only after review.
