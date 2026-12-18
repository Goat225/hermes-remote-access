# Troubleshooting — cross-platform

Full symptom tables: repo `docs/troubleshooting.md`.

## Connection vs permission

- **Connection refused/timeout** = host down or sandbox container stopped
  (fail-closed). Investigate the host.
- **Connected but answers “not found”** = command ran in the jail; your grant
  string or path is wrong, not the host.
- **Authentication denied** = wrong identity/key or key file permissions — not
  an outage. Fix the user/key, do not retry the same identity.

## Linux

- Exact-command match: any extra flag, trailing space, pipe or chain falls to
  the jailed branch. Send granted strings verbatim; parse output locally.
- A diagnostic command saying “not found” means its grant is missing or drifted
  — compare against the target's verify output, never another host's.
- Do not combine config validation with an early-exit filter under pipefail;
  capture the output first.
- Socket-activated sshd: the privilege-separation directory may need to exist
  before validation; a reload can briefly collide with the socket unit. Verify
  from outside after reload.
- End sshd drop-ins with a `Match all` terminator and check both the managed
  user's effective config and the root view.
- Container hygiene: duplicate mount destinations fail create; bind directories
  not files; log groups resolve at deploy.
- Network inside the sandbox is empty by design — no loopback route, no
  outbound. Do not probe ports from inside.
- Docker engine restart can desync a running container (every jailed command
  fails though host diagnostics work): remove the container and re-run setup;
  scratch data survives. Pin the image or exclude the container from updaters.
- Disk health: expand NVMe controllers to namespace devices; judge `smartctl`
  by output text, not exit code; re-run setup after hardware changes.
- Rollback removes the credential first; user removal intentionally leaves the
  data directory behind.

## No-Docker rbash

- Command names with `/` are refused; use bare whitelisted names. Absolute
  paths work only as arguments.
- Redirection is refused; pipes to whitelisted binaries are allowed.
- No `find`, `awk`, `sed`, `python`, `perl`, `tar`, `sleep`, `ss`, `ip`, `top`
  in the locked path. Use two SSH probes plus a local delay for deltas.
- Journal storage is volatile unless explicitly persisted; RAM logs vanish on
  reboot.
- Pre-existing group with a different GID aborts setup — align the configured
  GID.

## Windows

- Service exits with 1067/7034 and no log → host-key or data-directory
  permissions (see `windows-openssh.md`).
- Diagnostics fail with access denied in MONITOR → network-logon token. Use
  registry/.NET/native tools, not service/WMI queries; run `selftest`.
- Firewall rule queries need client-side filtering; one parameter form errors
  on Windows 11.
- Event windows: use time-bounded commands; never enumerate a long Security
  window. Audit failures are informational level.
- 32-bit uptime counter silently missing in Windows PowerShell 5.1; registry
  product name says Windows 10 on 11; scheduled-task CSV repeats per trigger.
- Keep PowerShell ASCII-only; parse-check before elevated runs.
- From ADMIN back to MONITOR requires the admin rollback script to remove
  Administrators membership.

## Proxmox / OpenWrt

- Proxmox: read-only token intersection on PBS; cluster-wide PVE token; per-
  route privilege probes; different task-ID layouts; short default task window.
- `namespace not found` on PBS backup connect = backing store unreachable.
- OpenWrt: any unsupported key option silently invalidates the whole key line;
  edit the dropbear key file directly; `/etc` survives sysupgrade but not a
  factory reset.
- OpenWrt rpcd/ubus read-only account: `session.login` status 6 = login
  section/credential/group; `log read` returns status 0 + empty unless
  `"stream": false`; malformed ACL JSON loads nothing — validate with
  `jsonfilter`; denials are JSON-RPC `-32002` or ubus status `6` inside a
  successful result.

## Skill install

If Hermes refuses the skill install with a “dangerous” verdict, do not bypass
blindly — inspect the findings, and prefer pointing the external-skills config
at the cloned repository or installing with `--force` only after review.
