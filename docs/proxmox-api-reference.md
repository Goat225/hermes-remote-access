# Proxmox read-only API reference (PVE + PBS)

For read-only tokens (PBS `Audit` on `/`, PVE `PVEAuditor` on `/`). Privilege
checks are **per-route**: one 401 does not mean the token is broken — probe each
endpoint you plan to rely on.

## Endpoint map

### PBS (port 8007, header `PBSAPIToken <user@realm!tokenid>:<secret>`)

| Endpoint | Verdict |
|---|---|
| `GET /nodes/{node}/tasks?limit=&start=&since=` | OK — task list, paginated; row type field is `worker_type` (no `type`), `status` is the raw result string |
| `GET /nodes/{node}/tasks/{upid}/log` | OK — rows key text on `t`; whitespace-only rows are legal (worker died before logging) |
| `GET /admin/datastore/{store}/status` | OK |
| `GET /admin/datastore/{store}/namespace` | OK — namespace listing |
| `GET /config/datastore` | OK — datastore list incl. per-store `gc-schedule` |
| `GET /config/prune` · `/config/verify` · `/config/sync` | OK — job definitions with schedules |
| `GET /datastores` | **401** with Audit — do not chase; use `/config/datastore` |
| `/etc/proxmox-backup/*.cfg` files | root-only, not readable from the jail |

### PVE (port 8006, header `Authorization: PVEAPIToken=<user@realm!tokenid>=<secret>`)

| Endpoint | Verdict |
|---|---|
| `GET /cluster/tasks` | OK — cluster-wide list; default window is short (~50 rows ≈ 1–2 days); it does **not** accept `limit` (400 Parameter verification failed) |
| `GET /nodes/{node}/tasks?limit=&since=` | OK — use this for history walks |
| `GET /cluster/backup` | OK — vzdump job definitions (id, schedule, storage, enabled) |
| `GET /nodes/{node}/storage` | OK — storage list (type, enabled) |
| `GET /nodes/{node}/storage/{store}` detail | **401** — detail (namespace etc.) is not exposed cleanly; authoritative source is the owner's root `grep /etc/pve/storage.cfg` (pmxcfs is root-only) |

## UPID formats differ between PVE and PBS

- PVE: `UPID:<node>:<pid>:<pstart>:<starttime>:<WORKER_TYPE>:<worker_id>:<authid>:`
  → worker type = **index 5**.
- PBS: `UPID:<node>:<pid>:<pstart>:<starttime>:<worker_id>:<WORKER_TYPE>:<store>:<authid>:`
  → worker type = **index 6** (one field longer: worker id at 5, target store at
  7). Parsing a PBS UPID at the PVE index yields a hex worker id that looks like
  a task type. Use the right index per system, or API-provided fields when a
  row carries them.

## Pagination and task-history windows

- PVE `/cluster/tasks` accepts no `limit` and returns only a small default
  window (~50 rows). For "when did this last succeed" or multi-week failure
  history, walk per node: `GET /nodes/{node}/tasks?limit=1000&since=<epoch>`
  until a short page returns.
- PBS supports `start` + `since` on
  `GET /nodes/{node}/tasks?limit=&start=&since=`; paginate the same way.
- Sorting is by starttime; a weekly failure can sit beyond the first page, so an
  un-paginated glance under-reports outages.
- `status` is `OK` or the raw error string. A failed task can legitimately
  return only whitespace log lines (worker died before logging) — judge by
  status, not log presence.

## Job inventory recipe

1. **Definitions**: PVE `GET /cluster/backup` (vzdump jobs: schedule + target
   storage); PBS `GET /config/{datastore,prune,verify,sync}` (schedules incl.
   per-datastore `gc-schedule`).
2. **Execution history**: walk PBS `/nodes/{node}/tasks` with
   `limit=1000&start=N` and `since=<epoch>` until a short page returns; parse
   worker type + store from the UPID; group by `type -> store`; sort by
   starttime.
3. **Last success**: filter task rows by type + store + `status == 'OK'`. A job
   whose target store has zero successful rows in the window has not succeeded
   even if its config looks enabled.
4. **PVE failure history** beyond the cluster window: per-node
   `/nodes/{node}/tasks?limit=1000&since=`.

Deduplicate watcher state **globally by task UPID**, not per queried host: a PVE
cluster serves the same `/cluster/tasks` list from every node, so per-host
dedupe double-alerts one failure.

## PBS sync job schema (verified on PBS 4.2.14)

Field names from the live GUI bundle (`/js/proxmox-backup-gui.js`; docs can omit
them):

- `transfer-last` — maximum snapshots transferred per group per run
- `group-filter` — backup-group multi-select
- `ns` / `remote-ns` — namespace scoping
- `remove-vanished`, `owner`, `verified-only`, `encrypted-only`

Design notes:
- Direction: a sync job pulls `remote-store` INTO the local `store`. A
  single-box setup needs a self-remote (host = own IP) and a token with
  `DatastoreReader` on the SOURCE datastore.
- Size control knobs are independent: `transfer-last`, `group-filter`,
  namespace scoping, `remove-vanished`.
- “Latest N + one weekly anchor”: daily sync with `transfer-last=2` lets every
  snapshot transit; a target prune with `keep-last=2 + keep-weekly=2` converges.
  `transfer-last` alone cannot pick an older snapshot — calendar retention is a
  prune property.
- Sync is chunk-level incremental: daily vs weekly cadence moves the same total
  bytes; prune costs no WAN; a missed run self-heals.
- Source retention bounds the lookback: read the source prune job's `keep-*`
  values before promising weekly/monthly anchors.
- `remove-vanished` interacts with `group-filter`: restricting the filter after
  a first all-groups sync makes excluded groups “vanished” on the target and
  deletes them. Decide the filter before the seed sync.
- Sync window vs target retention: keep the sync window ≥ the retention span the
  prune must satisfy.

### Self-remote bring-up checklist

1. Identity + ACL: token (e.g. `hermes-sync@pbs!sync`) with
   `DatastoreReader` on `/datastore/<source>` — granted to **both** token and
   user. Verify with
   `proxmox-backup-manager user permissions '<user>!<token>' --path /datastore/<source>`.
2. Remote: host = the box's live IP — verify `getent hosts <name>` and a TLS
   handshake on `:8007` before trusting the field; a wrong address surfaces only
   at first sync.
3. Fingerprint: mandatory. Pin the live SHA-256:
   `echo | openssl s_client -connect <ip>:8007 -servername <name> 2>/dev/null |
   openssl x509 -noout -fingerprint -sha256`. Cross-check against any fingerprint
   already recorded in PVE storage config for the same PBS.
4. Token secret handling: displayed once; if lost, delete + regenerate the token
   and **re-apply both ACL lines**.
5. Verification: read-only Audit tokens cannot enumerate remotes
   (`GET /config/remote` returns a permission-filtered list; direct GETs may
   403 while a remote exists). Confirm with the owner's root
   `proxmox-backup-manager remote list`.

## Backing-store failure signatures (general)

When a PBS datastore sits on a remote/CIFS share and the share dies, expect
task errors `EHOSTDOWN: Host is down` (prune/GC/backup), backup-connect
`namespace not found` (datastore metadata unreadable — not a namespace config
error when no namespace is configured), datastore status 400
`unable to open chunk store … No such device (os error 19)`, and kernel
`CIFS: … has not responded in 180 seconds. Reconnecting...`.

Discriminators during a live trigger: whether the task fails, whether the
remote host still answers ping, and the remote host's `dmesg -T` after the event
(undervoltage/USB-reset lines; a new boot timestamp means it rebooted). A target
that dies only under transfer load cannot be fixed by moving the schedule —
restructure to bounded chunk-level sync and fix/replace the target.
