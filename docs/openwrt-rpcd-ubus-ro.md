# OpenWrt / GL.iNet — read-only rpcd / ubus account

A no-shell, read-only access channel for OpenWrt appliances (stock OpenWrt,
GL.iNet firmware, flashed APs with LuCI). Instead of an SSH key that is
root-equivalent, the appliance's own `rpcd` layer gets a dedicated login bound
to a read-only ACL group, served over the LAN-side `/ubus` JSON-RPC endpoint.

This **complements** [`openwrt-dropbear.md`](openwrt-dropbear.md): the dropbear
key stays root-equivalent and owner-controlled; the rpcd role answers the
routine read-only questions — DHCP leases, Wi-Fi clients, firewall/DHCP config,
log ring, system info — without SSH, a shell, or a root credential.

**Tested on:** GL.iNet GL-BE9300, firmware 4.10.3 (OpenWrt 23.05-SNAPSHOT).
Stock OpenWrt 24.x should behave the same for the standard `rpcd` /
`luci-rpc` objects, but object and method names vary by build — verify them
with `ubus list` before writing the ACL (see Requirements).

## What you get

Read-only JSON-RPC calls for:

- system board / info (`system.board`, `system.info`)
- network interfaces, devices, wireless status (`network.*`)
- associated Wi-Fi clients (`hostapd.* get_clients`)
- DHCP leases and host hints (`luci-rpc getDHCPLeases`, `getHostHints`)
- UCI state/read for `dhcp`, `firewall`, `system`, `network`, `wireless`
- literal files (leases, `/proc/net/*`, `/proc/loadavg`, `/proc/meminfo`,
  `/etc/config/{dhcp,firewall,system,wireless}`)
- the log ring (`log.read`, syslog/kernel as the ring holds them)

No SSH, no shell, no `file.exec`, no `uci.set`, no `list write` group.

## Requirements and discovery

On the appliance you need `rpcd`, `uhttpd` with `uhttpd-mod-ubus`,
`rpcd-mod-file`, and the standard `luci-rpc` / `hostapd.*` ubus objects.
Install missing packages first if necessary (`opkg` on OpenWrt 23.05,
`apk` on snapshot / 25.12+), e.g. `uhttpd-mod-ubus`, `rpcd-mod-file`, `jsonfilter`.

Discovery (no credentials needed):

```sh
# LuCI / ubus port: stock OpenWrt -> :80 (or :443), GL.iNet 4.x LuCI -> :8080
# (/ubus is served by the same uhttpd as LuCI.)
curl -s -X POST http://<gateway>/ubus -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"list","params":{}}' | head -c 400; echo

# On the router as root: which objects actually exist on this build
ubus list
```

HTTP 200 with an object array means `uhttpd-mod-ubus` is present. The object
list tells you which modules are installed: `file` => `rpcd-mod-file`,
`hostapd.*` => per-radio client queries, `luci-rpc` => LuCI RPC helpers.

**Check method names against the firmware before writing the ACL** — an ACL
entry for a method the build does not implement loads fine and silently does
nothing. On the router, `ubus -v list <object>` lists each object's methods.

## Create the read-only account

Run as root on the appliance (interactive; the owner pastes it). The ACL file
below matches `scripts/openwrt/hermes-readonly.acl.json` in this repo.

### 1. Install the ACL file

```sh
cat > /usr/share/rpcd/acl.d/hermes-readonly.json <<'EOF'
{
  "hermes-readonly": {
    "description": "Read-only diagnostics for Hermes Agent. No write scope, no file.exec.",
    "read": {
      "ubus": {
        "session": [ "access", "login" ],
        "log": [ "read" ],
        "system": [ "board", "info" ],
        "service": [ "list" ],
        "network.interface": [ "dump" ],
        "network.device": [ "status" ],
        "network.wireless": [ "status" ],
        "hostapd.*": [ "get_clients" ],
        "luci-rpc": [ "getDHCPLeases", "getHostHints", "getNetworkDevices", "getWirelessDevices", "getBoardJSON" ],
        "uci": [ "get", "state", "changes" ],
        "file": [ "read" ]
      },
      "uci": [ "dhcp", "firewall", "system", "network", "wireless" ],
      "file": {
        "/tmp/dhcp.leases": [ "read" ],
        "/proc/net/arp": [ "read" ],
        "/proc/net/nf_conntrack": [ "read" ],
        "/proc/net/dev": [ "read" ],
        "/proc/loadavg": [ "read" ],
        "/proc/meminfo": [ "read" ],
        "/etc/hosts": [ "read" ],
        "/etc/config/dhcp": [ "read" ],
        "/etc/config/firewall": [ "read" ],
        "/etc/config/system": [ "read" ],
        "/etc/config/wireless": [ "read" ]
      }
    }
  }
}
EOF
chmod 644 /usr/share/rpcd/acl.d/hermes-readonly.json

# Validate BEFORE restarting rpcd: malformed JSON loads nothing while the
# login still succeeds, so every call is denied and it looks like a wrong ACL.
jsonfilter -i /usr/share/rpcd/acl.d/hermes-readonly.json \
  -e '@["hermes-readonly"].description'
```

`jsonfilter` prints the description on success and errors on malformed JSON.

### 2. Create the rpcd login

```sh
read -rsp 'ubus password: ' PW && echo
uci add rpcd login
uci set rpcd.@login[-1].username='hermes'
uci set rpcd.@login[-1].password="$(uhttpd -m "$PW")"
uci add_list rpcd.@login[-1].read='hermes-readonly'
unset PW
uci commit rpcd
/etc/init.d/rpcd restart
```

- **No `list write` line.** Omitting the write group is the read-only role;
  `list write` would imply read and grant state-changing calls.
- `uhttpd -m` hashes the password, so the login section carries a hash and no
  `/etc/shadow` / system account is needed. (If you prefer an existing system
  user instead, use `option password '$p$<user>'` — but the inline hash has
  fewer moving parts.)
- The login section is stored in `/etc/config/rpcd`. If the box already has
  other `config login` sections, check `uci show rpcd` before assuming
  `@login[-1]` is the one you just added.
- If the LuCI login form misbehaves after the change: `uhttpd reload`.

### 3. Persistence across upgrades

```sh
echo '/usr/share/rpcd/acl.d/hermes-readonly.json' >> /etc/sysupgrade.conf
```

`/etc/config/rpcd` lives under `/etc/config`, which sysupgrade keeps by
default. This is best-effort only — vendor upgrade paths may ignore the list,
so always re-run the selftest after a firmware upgrade and re-paste the blocks
above if the role is gone.

## Hermes-side setup

On the Hermes host, store the three connection values in `~/.hermes/.env`
(mode 600 — never commit them, never echo them):

```
ROUTER_UBUS_URL=http://<gateway>/ubus          # GL.iNet 4.x: http://<gateway>:8080/ubus
ROUTER_UBUS_USER=hermes
ROUTER_UBUS_PASSWORD=<the password you set on the router>
```

Load them into the environment at use time, then run the client:

```sh
python3 scripts/openwrt/ubus-readonly-client.py list
python3 scripts/openwrt/ubus-readonly-client.py logs 200
python3 scripts/openwrt/ubus-readonly-client.py call system board
python3 scripts/openwrt/ubus-readonly-client.py call system info
python3 scripts/openwrt/ubus-readonly-client.py call file read '{"path":"/tmp/dhcp.leases"}'
python3 scripts/openwrt/ubus-readonly-client.py call uci state '{"config":"dhcp"}'
python3 scripts/openwrt/ubus-readonly-client.py selftest
```

The client is stdlib-only Python 3. It forces `"stream": false` on `log.read`
(see Field notes). `ROUTER_UBUS_URL` is required; `ROUTER_UBUS_USER` defaults to
`hermes`.

### Acceptance gate: `selftest`

Exit 0 = all checks passed:

- `login: OK as hermes`
- 3 PASS reads: `system.board`, `system.info`, `log.read` with a **non-empty**
  payload (an empty payload or an empty log ring is a failed read)
- 2 PASS denials: `uci.set` against a nonexistent config and `file.exec "true"`
  (both probes are harmless if the ACL is wrong: the ACL check runs before the
  config lookup, and `true` changes nothing). A denial PASS requires ubus status
  `6` (`PERMISSION_DENIED`) or JSON-RPC `-32002` (`Access denied`);
  `NOT_FOUND` / `METHOD_NOT_FOUND` (status 4/3) is a FAIL — those mean the probe
  target or method does not exist, not that the ACL refused it.

The template ACL above grants exactly what the selftest needs for its positive
checks (`system.board`, `system.info`, `log.read`). Do not declare the account
working until `selftest` exits 0.

## Read-only is not secret-free

A read-only role can still read secrets the device exposes to that scope:

- `/etc/config/wireless` contains the Wi-Fi PSK (`option key ...`).
- `network.wireless status` includes key fields for the radios.
- `luci-rpc getWirelessDevices` embeds PSK / mesh-key fields.

Grant those only if you need them (the template includes them because config
audits are a primary use case). Say this out loud when proposing the account
instead of letting "read-only" imply "harmless". The role also adds a password
credential on the LAN-side LuCI `/ubus` endpoint — keep it LAN-only and grant
no write group. Note the password crosses that LAN in cleartext over plain
HTTP — prefer the HTTPS LuCI port where the firmware serves one (GL.iNet 4.x:
`:8443`).

## Field notes (verified on GL-BE9300 4.10.3 / OpenWrt 23.05)

- **`log read` needs `"stream": false`.** logd's read defaults to streaming,
  and the `/ubus` JSON bridge cannot carry a stream: it returns
  `{"result":[0]}` — status OK, empty payload — which is indistinguishable
  from a denial. With `{"lines":N,"stream":false}` the ring comes back. The
  client forces the flag; a direct caller must set it too.
- **Denials arrive in two shapes — parse both.** Object/method scope failures
  are JSON-RPC error `-32002` / "Access denied"; path/config scope failures are
  a normal result carrying ubus status `6` (`PERMISSION_DENIED`). A checker that
  only greps for `-32002` reads status 6 as success.
- **ACL file paths are literal.** rpcd does no globbing: `/tmp/dhcp.leases`
  matches itself only. A path entry also gates the method — `["read"]` on a path
  makes `file stat` on it denied, and object-level grants alone are not enough;
  add `stat`/`lstat` (or `list` for directory listings) to the path's array if
  you need them.
- **A malformed ACL JSON loads nothing while login still succeeds** — every call
  then returns denied, which looks like a wrong ACL instead of a broken one.
  Validate with `jsonfilter` before restarting rpcd (usual cause: a trailing
  comma).
- **`session.login` status 6 is an authentication/ACL failure, not a path-scope
  denial**: the login section is missing, the credential no longer matches, or
  the referenced read group is absent. Check those three in order.
- **Dead ACL entries are silent.** An entry for a method this firmware does not
  implement loads fine and returns status `3` (`METHOD_NOT_FOUND`) only at call
  time — e.g. `hostapd.* get_config` returns status 3 on 4.10.3 even when
  granted (`get_clients` works). Write ACLs from the object/method list, not
  from memory.
- **`system.info` `load` is fixed-point ×65536.** `[20960, 18304, 11136]` is
  `0.32 / 0.28 / 0.17`; divide before reporting. Cross-check `/proc/loadavg`
  (readable via the ACL's literal path).
- **Units change inside one object.** `memory.*` values are bytes; `root` and
  `tmp` totals are KB — sanity-check against RAM/tmpfs size before calling a
  filesystem full.
- **`uci state` payload shape:** `result[1].values` is keyed by SECTION NAME;
  each entry carries `.type` / `.name` / `.index`. Filter on `.type`, never the
  bare key `type`. An entry holding an ARRAY where siblings hold strings is a
  real config deviation (a converted `list` option), not a rendering quirk.
- **Log timestamps are epoch MILLISECONDS** (`result[1].log[*].time`). Date
  every error before interpreting it — entries inside the boot window are a
  startup race, not necessarily the reported symptom.
- **`/proc/net/nf_conntrack` reads back a partial window** (one seq_file
  chunk). A busy /24 showing a dozen entries is truncation, not an idle network;
  report it as unmeasured unless you can page to EOF.
- **`iwinfo assoclist` is not the client list.** On 4.10.3 its per-station
  fields are defaulted garbage (identical signal, `authorized: false`); use
  `hostapd.* get_clients` for signal and byte counters. `iwinfo info` can hang
  with a ubus timeout on this build — take the channel from
  `luci-rpc getWirelessDevices` (`<dev>.iwinfo.channel`) or `get_clients`
  (`freq`) instead.

## What this account cannot see

Runtime `iptables-save` / `nft list ruleset` counters, `ps`/`top` per-process
detail, and files outside the ACL's literal paths. Kernel messages are not in
that gap — they appear in the log ring with a `kernel` source. If you need any
of the rest, that is the dropbear root shell (`openwrt-dropbear.md`), a
deliberate owner decision separate from this role.

### Extending the ACL

Add objects/methods/paths to the same group, validate with `jsonfilter`, then
`/etc/init.d/rpcd restart`. Optional grants deliberately left out of the
template:

- `iwinfo` (`info`, `assoclist`, `scan`) — useful on some builds, but `info`
  hangs and `assoclist` fields are defaulted on 4.10.3; `scan` briefly takes
  the radio off-channel (1–3 s client hiccup). Add only if you need them.
- `hostapd.* get_config` — returns status 3 on 4.10.3 and can expose key
  material; `get_clients` covers client data.
- `dnsmasq.metrics`, `network.rrdns dump`, `network.get_proto_handlers` — not
  needed for the documented queries; `network.rrdns dump` returns status 3 on
  this firmware.

## Verify

```sh
python3 scripts/openwrt/ubus-readonly-client.py selftest   # exit 0 = pass
```

## Rollback / revoke

```sh
# On the router: identify the right login section first if others exist
uci show rpcd | grep -B1 -A3 "username='hermes'"
uci delete rpcd.@login[N]        # N from the output above
uci commit rpcd
rm -f /usr/share/rpcd/acl.d/hermes-readonly.json
sed -i '\|/usr/share/rpcd/acl.d/hermes-readonly.json|d' /etc/sysupgrade.conf
/etc/init.d/rpcd restart
```

Then delete the `ROUTER_UBUS_*` entries from `~/.hermes/.env` on the Hermes
host and confirm the selftest now fails at login.
