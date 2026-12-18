# Proxmox VE and Proxmox Backup Server

Two independent access layers for PVE and PBS hosts, usable together:

1. **SSH jail** — the no-Docker rbash build (`scripts/linux/hermes_access_setup_nodocker.sh`)
2. **Read-only API token** — for task logs, job definitions and history that are
   not file-readable from the jail

All example identities below use the `hermes-ro` read-only account; substitute
your own names.

## Layer 1 — no-Docker rbash SSH jail

PVE and PBS are Debian hosts without Docker in the intended use, so use the
rbash variant (`scripts/linux/hermes_access_setup_nodocker.sh`, described in
`linux-nodocker-rbash.md`).

### What the jail should be granted

| Host | DIAG grants (examples) |
|---|---|
| PVE | `journalctl -b0 -n 500 --no-pager`, `journalctl -p 3 -b --no-pager`, `journalctl -b -1 -p 3 --no-pager`, `journalctl -t vzdump -n 300 --no-pager`, `dmesg -T`, unit tails for `pvedaemon`, `pveproxy`, `pvestatd`, `pve-cluster`, `pvescheduler` |
| PBS | boot/error journal tails + `dmesg -T` + unit tails for `proxmox-backup` and `proxmox-backup-proxy` |

Notes that make deployment work:

- **Scheduled PVE backup jobs run under `pvescheduler`**, not a `vzdump`
  service unit. Use the `-t vzdump` journal tag for job start/finish/errors.
- **Journal access comes from group membership**, not a privilege grant. Plain
  `journalctl -u <unit> -n N` works bare in the rbash jail; pinning a DIAG argv
  is extra belt-and-suspenders and needed for `dmesg`/`smartctl`/`mdadm`.
- **SMART/MD device lists must be resolved by the deployer.** Run
  `smartctl --scan-open`; on hosts whose storage is virtio (`/dev/vd*`) the scan
  can miss disks, so fall back to `lsblk -dn -o NAME,TYPE` and pass explicit
  block devices. Never pass a device list that could resolve to zero entries —
  fail closed and fix the list.
- Add `DIAG_ALLOW` argv exactly as the target host sees them (absolute paths
  differ between hosts). Re-run setup after package upgrades that move binaries.
- An unprivileged LXC has no exposed block devices: skip `SMART_DEVS`/`MD_DEVS`
  and use journal/socket/HTTP probes instead.

### Deploy sketch

```bash
# on the Hermes host
ssh-keygen -t ed25519 -N '' -C "hermes@<hermes-host>" -f ~/.ssh/hermes-<pve-host>
scp -r hermes-remote-access/ root@<pve-host>:/root/
scp ~/.ssh/hermes-<pve-host>.pub root@<pve-host>:/root/hermes-<pve-host>.pub

# on the PVE/PBS host (root)
cd /root/hermes-remote-access
HERMES_PUBKEY="$(cat /root/hermes-<pve-host>.pub)" \
DIAG_ALLOW="/usr/bin/journalctl -b0 -n 500 --no-pager|/usr/bin/journalctl -p 3 -b --no-pager|/usr/bin/journalctl -b -1 -p 3 --no-pager|/usr/bin/journalctl -t vzdump -n 300 --no-pager|/usr/bin/dmesg -T" \
  bash scripts/linux/hermes_access_setup_nodocker.sh

bash scripts/linux/hermes_verify_nodocker.sh
```

Hostname-bound one-shot deploy scripts are the recommended production pattern
(see `operations.md`): bind the key to one hostname, embed the public key, abort
on mismatch, keep constants frozen so re-runs are byte-identical.

## Layer 2 — read-only API tokens

For data not exposed as files: task lists, task logs, backup/prune/verify/sync
job definitions.

### PBS token

- User/token: `hermes-ro@pbs!hermes` with role **`Audit`** on `/`
- Auth header: `PBSAPIToken <user@realm!tokenid>:<secret>`
- Create (as root on PBS):

```bash
proxmox-backup-manager user create hermes-ro@pbs --password '<random>' || true
proxmox-backup-manager user generate-token hermes-ro@pbs hermes
# grant the role TWICE — token and user (effective permissions are the intersection):
proxmox-backup-manager acl update / --auth-id 'hermes-ro@pbs!hermes' --role Audit
proxmox-backup-manager acl update / --auth-id 'hermes-ro@pbs'         --role Audit
```

**PBS effective rights = token ACL ∩ user ACL.** A token-only ACL yields empty
effective permissions (`proxmox-backup-manager user permissions
'hermes-ro@pbs!hermes' --path /` prints nothing while `GET /access/acl` shows
the token entry). Grant the role to both.

### PVE token

- User/token: `hermes-ro@pve!hermes` with role **`PVEAuditor`** on `/`
- Auth header: `Authorization: PVEAPIToken=<user@realm!tokenid>=<secret>`
- **PVE effective rights are also the intersection of token and user ACLs**
  (`privsep=1`): create the user, add its token, then grant `PVEAuditor` to
  **both** the token and the user. A token-only ACL yields empty effective
  permissions (`GET /access/permissions` returns `{}` and list endpoints such
  as `/cluster/resources` / `/nodes/{node}/qemu` return empty sets), even
  though `/api2/json/version` still answers 200.

```bash
pveum user add hermes-ro@pve --comment "Hermes read-only" || true
pveum user token add hermes-ro@pve hermes --privsep 1
# Note: --users REJECTS token ids ("does not look like a valid user name") — use --tokens
pveum acl modify / --tokens 'hermes-ro@pve!hermes' --roles PVEAuditor
pveum acl modify / --users 'hermes-ro@pve' --roles PVEAuditor
```

**PVE effective rights = token ACL ∩ user ACL.** A token-only ACL yields empty
effective permissions — grant the role to both. Verified on PVE 9.2.20.

PVE users/tokens live in pmxcfs and are **cluster-wide**: creating the token on
one node serves all nodes — do not re-run `pveum user token add` per node
(`already exists`). Use the same secret on each node's Hermes-side config.

### Storing secrets on the Hermes host

- One file per host under `~/.hermes/secrets/` (e.g. `pve1.token`,
  `pbs.token`), mode `600`, contents = the raw token secret **only**.
- Never commit them. Test with a read-only API call from the Hermes host
  (`GET /api2/json/version` for PVE; `GET /api2/json/version` for PBS).
- Probe each endpoint you rely on: privilege checks are per-route. A 401 on one
  endpoint does not mean the token is broken.

## What to verify

- Token permissions: `proxmox-backup-manager user permissions …` for PBS;
  read-only API GETs for both (see `proxmox-api-reference.md` for a verified
  endpoint map).
- SSH jail: identity, negative controls, every granted argv verbatim.
- API watcher (if you build one): task-list dedupe must be global by task UPID —
  a PVE cluster returns the same `/cluster/tasks` list from every node.

## Troubleshooting notes

- **`namespace not found` from PBS** on backup connect means the datastore's
  backing store is unreachable/unreadable — **not** a namespace
  misconfiguration when no namespace is configured. Look for `EHOSTDOWN`,
  `No such device (os error 19)` or 180-second CIFS timeouts in the PBS journal
  and check `df`/`/proc/mounts` from the jail.
- **`/etc/pve/storage.cfg` is root-only** (pmxcfs) and not readable from the
  jail. Storage detail via API is not cleanly exposed; ask the owner to grep
  storage config when needed.
- **A read-only token cannot enumerate remotes** (`GET /config/remote` is
  filtered/403 while a remote exists). Confirm remotes with the owner's root
  `proxmox-backup-manager remote list`.
- **Self-remote sync** needs `DatastoreReader`/`Datastore.Read` on the SOURCE
  datastore (Audit alone cannot read chunks). The host field must be the box's
  live address, and a SHA-256 certificate fingerprint is mandatory (a blank value
  falls back to system CA trust and fails on self-signed certs).
- **PBS token re-creation:** re-apply BOTH ACL lines afterwards — do not assume
  ACLs survive a token delete/generate cycle.
- **Security note on secrets delivery:** never leave placeholder-looking
  `printf` commands in runbooks that someone can paste verbatim and overwrite
  real secret files; annotate templates clearly and verify tokens with a live
  API call afterwards.

## Rollback

- Remove the SSH jail: `bash scripts/linux/hermes_rollback_nodocker.sh`.
- PVE token: `pveum user token remove hermes-ro@pve hermes` (then remove the
  user if unused).
- PBS token: `proxmox-backup-manager user delete-token hermes-ro@pbs hermes`
  (or delete the user).
- Remove the secret files from the Hermes host.
