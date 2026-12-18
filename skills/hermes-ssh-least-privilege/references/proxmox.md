# Proxmox VE and Proxmox Backup Server

Full guide: `docs/proxmox.md`. API detail: `docs/proxmox-api-reference.md`.

Two layers, usable together:

1. **SSH jail** — clone the repo on the PVE/PBS host and run
   `scripts/linux/hermes_access_setup_nodocker.sh` (rbash variant; no Docker).
2. **Read-only API token** — for tasks, task logs, and job definitions that are
   not file-readable from the jail.

## SSH jail grants

- PVE: boot/error journal tails, `dmesg`, unit tails for `pvedaemon`,
  `pveproxy`, `pvestatd`, `pve-cluster`, `pvescheduler`, and the `vzdump` journal
  tag. Scheduled backup jobs run under **pvescheduler**, not a separate service.
- PBS: boot/error journal tails, `dmesg`, unit tails for `proxmox-backup` and
  `proxmox-backup-proxy`.
- Journal access comes from the account's log-group membership; unit queries
  work without extra grants.
- Resolve SMART/MD device lists at deploy time; if a device scan misses virtio
  disks, fall back to a block-device listing and pass explicit devices. Never
  pass a device list that could be empty.

## Read-only API tokens

- PBS: identity `hermes-ro@pbs!hermes`, role `Audit` on `/`, header
  `PBSAPIToken <id>:<secret>`.
- PVE: identity `hermes-ro@pve!hermes`, role `PVEAuditor` on `/`, header
  `Authorization: PVEAPIToken=<id>=<secret>`.
- **PBS effective rights are the intersection of token and user grants** —
  grant the role to both the token and the user, then confirm with the
  permission query tool.
- **PVE tokens are cluster-wide** — create once; the same secret works on every
  node. With `privsep=1` the token's effective permissions are also the
  **intersection of token and user ACLs** — grant the role to both the token
  and the user (a token-only ACL yields zero permissions; confirmed on PVE
  9.2.20). Some command-line ACL tools reject token identifiers in user fields;
  use the token option for the token ACL.
- Store each secret as its own file with owner-only permissions on the Hermes
  host; never in the repository or chat.

## Pitfalls

- Read-only tokens may get 401/403 on some routes while working on others —
  privilege checks are per-endpoint. Probe every endpoint you rely on.
- A read-only token cannot enumerate configured remotes; ask the host owner to
  list them with the management tool.
- **PVE and PBS task identifiers have different field layouts** — the worker
  type is at a different index in each. Parse with the right index per system.
- Cluster task lists have a short default window and do not accept a page-size
  parameter; walk per-node task lists with explicit limit/time parameters for
  history. PBS supports start/since pagination.
- Deduplicate alert state globally by task identifier: a cluster answers the
  same task list from every node.
- `namespace not found` on backup connect means the datastore's backing store
  is unreachable/unreadable — not a namespace configuration error when no
  namespace is configured. Look for host-down / device errors in the logs.
- The cluster storage config is root-only and not readable from the jail; ask
  the owner for it when storage detail is needed.
- PBS sync jobs need a datastore-read role on both token and user, a live host
  address, and a pinned certificate fingerprint. Re-applying ACLs is required
  after a token is recreated.
