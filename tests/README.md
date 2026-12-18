# Tests

## Linux harnesses (unshare user+mount namespace; no VM needed)

Run from the repository root:

```bash
unshare -Urm bash tests/harness.sh /tmp/hra-h1
unshare -Urm bash tests/harness_nodocker.sh /tmp/hra-h2
```

- `harness.sh` — end-to-end test for the Docker build (130 assertions): generated
  artifacts, fail-closed ordering, validation aborts, boundary/deny paths,
  rollback including Docker-down, sshd Match negative control. Uses real
  `visudo`/`sshd` and stub `docker`/privilege tools.
- `harness_nodocker.sh` — 38 assertions for the rbash build: rbash boundary,
  exact-argv privilege allowlist, validation aborts, idempotent re-run, verify,
  rollback ordering.

Both harnesses stub `getent` to report a `hermes` group as absent, so they pass
on hosts that already have a group with that name.

## OpenWrt ubus client mock test

No router needed — starts a local mock `/ubus` server and runs the client's
`selftest` against it (including the permissive-ACL and empty-log-ring regression cases):

```bash
python3 tests/ubus_client_test.py
```

## Windows acceptance sweeps (run from the Hermes host)

After deploying a Windows host (`docs/windows-openssh.md`):

```bash
HOST=<windows-host> USERNAME=hermes KEY=~/.ssh/hermes-<winhost> \
EXPECT_HOST=<windows-host> bash tests/windows_verify.sh

# after 20-deploy-act.ps1:
HOST=... KEY=... EXPECT_HOST=... bash tests/windows_verify_act.sh

# after 30-deploy-admin.ps1:
HOST=... KEY=... EXPECT_HOST=... bash tests/windows_verify_admin.sh
```

Defaults if env vars are omitted: `HOST=windows.lan`, `USERNAME=hermes`,
`KEY=~/.ssh/hermes-windows`, `EXPECT_HOST=$HOST`. Set them explicitly for your
host.

The ACT sweep expects the default allowlisted services from
`20-deploy-act.ps1` (`Spooler`, `BITS`, `W32Time`); adjust if you deployed a
different service list. The ADMIN sweep is destructive-capable and only applies
after the ADMIN tier is deployed.

## Static checks

- `bash -n` over every `scripts/linux/*.sh` and `tests/*.sh`
- PowerShell scripts must be pure ASCII; parse-check with
  `[System.Management.Automation.Language.Parser]::ParseFile()` when `pwsh` is
  available
- no secrets, internal hostnames, or private IPs in the tree (see the
  sanitization audit in the project history)
