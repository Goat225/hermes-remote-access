# Linux no-Docker — rbash MONITOR + DIAG

Repo scripts: `scripts/linux/hermes_access_setup_nodocker.sh`,
`hermes_verify_nodocker.sh`, `hermes_rollback_nodocker.sh`. Full guide:
`docs/linux-nodocker-rbash.md`.

Use on small hosts or systemd containers where Docker is unavailable.

## Model

- dedicated key-only account (uid/gid 3720) with `rbash` as shell
- `PATH` locked to a root-owned directory of curated read-only command links:
  `cat ls head tail grep df free uptime wc du uname id hostname ps journalctl tee`
- exact fixed-argv read-only diagnostics via a privilege allowlist
- account joins the log-reading groups so journals/syslog read without extra
  privilege
- **LITE confinement**: no read-only rootfs, no network namespace. No ACT tier.

## rbash behaviour to respect

- invoke whitelisted commands **bare** — any command name containing `/` is
  rejected
- output redirection is rejected (including stderr redirects); **pipes to
  whitelisted binaries are allowed**
- absolute paths still work as arguments (`cat /some/absolute/path`)
- no `find`, `awk`, `sed`, `python`, `perl`, `tar`, `sleep`, `ss`, `ip`, `iw`,
  `top`, `pidof` in the locked path — widen nothing

## Diagnostics

- `DIAG_ALLOW`: absolute fixed argv, no shell metacharacters, no colon; the
  first token must be in the read-only allowlist. Frozen into the manifest.
- `SMART_DEVS` / `MD_DEVS`: pass explicit devices or resolve at deploy time;
  omit on hosts with no block devices (e.g. unprivileged LXC) rather than
  passing an empty `auto`.
- Journal access comes from group membership: plain unit queries work without
  an extra grant.

## Pitfalls

- **CPU / network deltas:** run two SSH probes separated by a local sleep and
  sample per-process stats or interface counters; a single `%CPU` reading is a
  lifetime average.
- **Journal persistence:** `Storage=auto` with an empty journal directory stays
  volatile, and RAM-backed log directories vanish on reboot. For crash
  forensics use real-time file logging or a journal snapshot.
- **Pre-existing group with another GID:** setup aborts unless the group matches
  the configured GID; align `HERMES_GID` or use a clean host.
- **Hostname-bound deploy wrappers are the safe fleet pattern:** verify the
  target hostname, embed the host's public key, freeze constants so re-runs are
  identical, and never fall back to an unknown key file.

## Verify

```bash
bash scripts/linux/hermes_verify_nodocker.sh
bash scripts/linux/hermes_rollback_nodocker.sh
```
