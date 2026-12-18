# OpenWrt / GL.iNet — read-only rpcd/ubus account

Repo assets: `docs/openwrt-rpcd-ubus-ro.md`,
`scripts/openwrt/hermes-readonly.acl.json`,
`scripts/openwrt/ubus-readonly-client.py`.

Use when the agent needs read-only OpenWrt / GL.iNet data (DHCP leases, Wi-Fi
clients, firewall/DHCP config, log ring, system info) and the owner will not
hand out a root SSH key. Complements `openwrt-dropbear.md`: the dropbear key
stays root-equivalent; this role has no shell and no write scope.

## Model

- `rpcd` login section (username + password hash) bound to a read-only ACL
  group in `/usr/share/rpcd/acl.d/<group>.json`; no `list write` group.
- JSON-RPC over the LAN-side `/ubus` endpoint served by the LuCI uhttpd —
  stock OpenWrt `:80`/`:443`, GL.iNet 4.x LuCI on `:8080`/`:8443`. The password
  crosses plain HTTP in cleartext — prefer `:8443` where offered.
- Not a sandbox: read-only is not secret-free. `/etc/config/wireless`,
  `network.wireless status` and `luci-rpc getWirelessDevices` can reveal the
  Wi-Fi PSK.

## Setup (owner-run paste block, root on the router)

1. Confirm `/ubus` answers (`POST list`) and check `ubus list` /
   `ubus -v list <object>` for this build's object and method names.
2. Install the ACL template to `/usr/share/rpcd/acl.d/hermes-readonly.json`
   (mode 644) and validate it with `jsonfilter` **before** restarting rpcd.
3. `uci add rpcd login` → username, `uhttpd -m` password hash, `list read
   'hermes-readonly'` → `uci commit rpcd` → `/etc/init.d/rpcd restart`.
4. Add the ACL path to `/etc/sysupgrade.conf`; verify after firmware upgrades.
5. On the Hermes host add `ROUTER_UBUS_URL`, `ROUTER_UBUS_USER`,
   `ROUTER_UBUS_PASSWORD` to the Hermes host environment file (see the repo
   guide); never echo them.

Exact blocks: `docs/openwrt-rpcd-ubus-ro.md`.

## Verify

```sh
python3 scripts/openwrt/ubus-readonly-client.py selftest
```

Exit 0 = login OK; PASS `system.board`, `system.info`, `log.read` (non-empty
payload / non-empty log ring); PASS denials `uci.set` (nonexistent config) + `file.exec "true"`
(only ubus status `6` or JSON-RPC `-32002` counts as a denial; `NOT_FOUND` /
`METHOD_NOT_FOUND` fails).

## Pitfalls

- `log.read` returns status 0 + empty payload unless `"stream": false` (the
  client forces it).
- Denials: JSON-RPC `-32002` for object/method scope, ubus status `6` inside a
  successful result for path/config scope — parse both.
- ACL file paths are literal (no globs); `["read"]` on a path does not grant
  `stat`.
- Malformed ACL JSON loads nothing while login still succeeds — validate with
  `jsonfilter` first.
- `session.login` status 6 = login section / credential / ACL group failure.
- `system.info` `load` is fixed-point ×65536; `memory.*` bytes vs `root`/`tmp` KB.
- `iwinfo assoclist` per-station fields are defaulted garbage and `iwinfo info`
  can hang — use `hostapd.* get_clients` and `luci-rpc getWirelessDevices`.
- `uci state` payload is `result[1].values` keyed by section name; filter on
  `.type`.
- Dead ACL entries are silent (status 3 at call time); write ACLs from the
  method list.
- `/proc/net/nf_conntrack` reads back a partial seq_file window.

## Rollback

Identify the login section by username (`uci show rpcd`), `uci delete
rpcd.@login[N]`, `uci commit rpcd`, remove the ACL file, restart rpcd, remove
the `ROUTER_UBUS_*` entries from the Hermes host environment file (see the repo
guide).

Full detail: `docs/openwrt-rpcd-ubus-ro.md`.
