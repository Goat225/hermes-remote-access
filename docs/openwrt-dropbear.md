# OpenWrt / busybox appliances (dropbear)

Use when giving Hermes SSH access to OpenWrt/busybox appliances (GL.iNet-style
routers, flashed APs, etc.). The Docker/rbash stack does not apply: these units
have no `useradd`, `sudo`, Docker, or rbash, and often ~512 MB RAM.

> **Read-only alternative:** if the agent only needs leases, Wi-Fi clients,
> config and logs, use the read-only rpcd/ubus account instead — no SSH and no
> root key. See [`openwrt-rpcd-ubus-ro.md`](openwrt-rpcd-ubus-ro.md).

## Key model

- One dedicated ed25519 key **per appliance**, installed in that unit's dropbear
  key file under `/etc/dropbear/` (standard OpenWrt path). Do **not** use
  `ssh-copy-id` — it writes the wrong path and adds no restrictions.
- The identity is **root-equivalent**. Confinement is not a sandbox; key custody
  is the boundary. Keep private keys only on the Hermes host at mode 600, and
  keep SSH LAN-only.
- Dropbear's key-file restrictions are a subset of OpenSSH's:
  `no-port-forwarding`, `no-agent-forwarding`, `no-X11-forwarding`, `no-pty`,
  `restrict`, `permitopen`, `command`. **Any unsupported restriction makes the
  entire line ignored** — the key is present, the client offers it, auth still
  fails. Do not use OpenSSH's `from=` source-address pin; it is not in the
  subset. Use the appliance firewall for source ACLs if needed.
- Installer sequence: back up the key file with a timestamp, remove any previous
  line for that unit (match key comment), append the current line, set mode 600,
  then verify key auth from the Hermes host. Idempotent and re-runnable.
- `/etc` survives sysupgrade; a factory reset does not — re-install after a reset.

## Example key line

```
no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty ssh-ed25519 AAAA... hermes@<unit>
```

## Verify

- `ssh <alias> 'cat /etc/openwrt_release'` — proves key auth and names the release.
- `ssh <alias> 'ubus call system board'` — object and method are separate argv.
- `ssh <alias> 'owut check'` — read-only update status.
- Check the appliance's key file has exactly one Hermes line for that unit
  before moving on.

## Upgrades and persistence

`owut upgrade` runs attended sysupgrade and keeps configuration by default,
including the key. Start it detached (`setsid`) so the reboot-driven SSH drop
does not kill the build/download; OpenWrt has no `nohup`. Verify key auth and
release after the unit returns, and upgrade one unit at a time.

## Revocation

Remove the key line from `/etc/dropbear/authorized_keys` (backup first), verify
that key auth now fails, and delete the private key from the Hermes host.

## Caveats

- No sandbox, no audit wrapper — the root shell is the root shell. Only install
  this on appliances you own, with LAN-only exposure.
- Keep the key comment tied to one unit so removal/replacement can match it.
