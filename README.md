# k8s-dqlite → managed etcd, in place (Canonical Kubernetes 1.35, Juju `k8s` charm)

Canonical Kubernetes 1.36 refuses to install on a cluster whose datastore is
k8s-dqlite ("upgrade blocked: k8s-dqlite is no longer supported in version 1.36
and later"). There is **no supported migration**. This directory holds the
unsupported in-place conversion that was rehearsed on three scratch clusters and
then run on a live 3-node cluster on 2026-12-14.

Use it at your own risk; rehearse on a scratch cluster first (see the end).

## Files

| File | Runs on | Purpose |
|---|---|---|
| `dqlite2etcd-ha.sh` | each control-plane node, as root | One phase per invocation; does the actual work. |
| `migrate.sh` | your Juju client | Pushes the script to every unit of a `k8s` application and runs the phases in order via `juju exec`. |

## What it was tested with

- `k8s` charm `1.35/stable` (rev 1846), snap `k8s` v1.35.0 (rev 4746), Ubuntu 24.04, Juju 3.6.31.
- 1-node and 3-node control planes. **No `k8s-worker` units** — workers were not tested.
- Charm config `bootstrap-datastore` empty (live cluster) or `dqlite` (scratch).
- Nodes need outbound HTTPS to github.com (to fetch `etcdutl`) and TCP 2379/2380 between each other.

## Before you start

1. The cluster must already be on **1.35** (go 1.32 → 1.33 → 1.34 → 1.35 one channel at a
   time, `juju run k8s/leader pre-upgrade-check` before each) and all units `active/idle`.
2. Check each node has free disk for a compressed copy of
   `/var/snap/k8s/common/var/lib/k8s-dqlite` and a few GB of RAM to spare.
3. Expect the Kubernetes API to be down for a few minutes (4.5 min on the live cluster,
   2 min on scratch). Running pods keep running; controllers that restart during the
   outage crash-loop for a few minutes afterwards and recover by themselves.

## Procedure

```bash
export JUJU_MODEL=<controller>:<model>
APP=k8s

./migrate.sh $APP push       # copy dqlite2etcd-ha.sh to /root on every unit
./migrate.sh $APP prep       # no downtime: backups, etcdutl download, certificates
./migrate.sh $APP run seed dump   # optional trial dump while live: check key count and "largest value" (< 1.5 MB)
./migrate.sh $APP migrate    # DOWNTIME: stop control plane, copy data, start etcd, start control plane
./migrate.sh $APP verify
```

The leader unit is the "seed". `migrate` stops at the first failing phase and prints
`FAILED: <unit> <phase>`; every phase can be re-run individually with
`./migrate.sh $APP run <unit|seed|others|all> <phase>`.

After `migrate`:

- If the app status becomes `bootstrap-datastore is immutable; revert to 'managed-etcd'`
  (happens when the config was explicitly `dqlite`): `juju config $APP bootstrap-datastore=managed-etcd`.
  With the config empty nothing is needed.
- Wait for all units `active/idle`, check `kubectl get pods -A` for anything not Running.

Then upgrade as usual:

```bash
juju run $APP/leader pre-upgrade-check
juju refresh $APP --channel 1.36/stable
```

## What the phases do

| Phase | Where | What |
|---|---|---|
| `backup` | all | tar of service args, `/etc/kubernetes`, k8sd state → `/root/dqlite2etcd/backup/` |
| `tools` | seed | download `etcdutl` for the snap's etcd version from the etcd GitHub release, verify SHA256 |
| `pki-ca` | seed | create etcd CA + apiserver client cert; store them in k8sd's cluster config (replicated to all nodes by k8sd, so no key travels through Juju). Datastore type is not changed yet. |
| `pki-node` | all | read CA from k8sd, issue this node's etcd server/peer certs into `/etc/kubernetes/pki/etcd/`; seed also writes `args/etcd` |
| `stop-cp` | all | record the current resourceVersion, stop kube-apiserver / controller-manager / scheduler |
| `dump` | seed | `k8s-dqlite migrator --mode backup-dqlite`: every key to `/root/dqlite2etcd/dump/` |
| `stop-dq` | all | stop+disable `k8s.k8s-dqlite`, cold tar of its directory, move the directory to `/root/dqlite2etcd/k8s-dqlite.old` |
| `load` | seed | throwaway plaintext etcd on 127.0.0.1:12379 → `migrator --mode restore-etcd` → delete `/registry/events/*` → `etcdutl snapshot restore --bump-revision <old+100000> --mark-compacted` into the real data dir → start `k8s.etcd` |
| `join` | others, one at a time | add as learner via the seed, write `args/etcd`, start `k8s.etcd`, promote |
| `flip` | seed | k8sd cluster config: `datastore.type = "etcd"`, drop the `k8s-dqlite-*` fields |
| `start-cp` | all | point kube-apiserver at `https://127.0.0.1:2379` with the client cert, drop the dqlite-only flags, restart k8sd (which starts the control plane) |
| `verify` | any | services, `k8s status`, nodes, non-running pods, etcd members and key count |

## Why it is done this way (lessons from the rehearsals)

- **The 1.36 block is two checks.** The snap's `post-refresh` hook fails if
  `/var/snap/k8s/common/var/lib/k8s-dqlite` exists and is non-empty, and k8sd 1.36 refuses to
  start the control plane if its stored datastore type is not `etcd`/`external`. Both must change.
- **The revision must not go backwards.** A plain key copy gives a new etcd that starts at
  revision ~0, far below what kubelets and controllers saw on dqlite. Their watches then stall
  silently: nodes go NotReady and new pods stay Pending until each client is restarted.
  `etcdutl snapshot restore --bump-revision --mark-compacted` starts etcd above the old
  revision and makes stale watches fail with "compacted", so clients re-list by themselves.
- **Events are dropped on purpose.** The copy loses leases/TTLs, so events would never expire.
- **`k8s-dqlite migrator` cannot do TLS**, hence the throwaway localhost-only plaintext etcd.
- **Snap binaries need the snap's library path, system `curl` must not get it** (`sn()` in the script).
- **k8sd starts the control plane itself after a restart**; a concurrent `snap start` fails with
  "change in progress", so `start-cp` waits before stepping in.
- **`k8sd sql`** (hidden subcommand, needs `--state-dir`) accepts `UPDATE`; JSON1 functions work;
  the statement must not contain `;`.
- k8sd never re-renders etcd args/certs for managed etcd after bootstrap/join, so the hand-made
  files stay. Later `juju add-unit` / `remove-unit` use the CA stored in k8sd's config; this was
  **not tested** after conversion.

## Charm upgrade gotchas seen along the way

- If the snap refresh fails once during `juju refresh` (e.g. `snap "k8s" has running apps`), the
  charm can sit forever in `Waiting for the snap to be installed` / `other units upgrading first...`.
  Check the peer data: `juju exec --unit <u> -- 'relation-get -r $(relation-ids upgrade) - $JUJU_UNIT_NAME'`.
  - Unit that should upgrade is `ready` but nothing happens: on that unit
    `relation-set -r <upgrade-rel-id> state=upgrading`, or (multi-unit) write any key into another
    unit's `upgrade` relation data to trigger `upgrade-relation-changed`.
- Skipping a minor channel blocks the units; refreshing to 1.36 on dqlite loops the snap refresh on
  one node (API flapping there) until the charm is refreshed back to `1.35/stable`.

## Rollback (before refreshing to 1.36)

Everything needed stays in `/root/dqlite2etcd/` on each node: `backup/args.tgz`,
`backup/etc-kubernetes.tgz`, `backup/k8sd.tgz`, `backup/k8s-dqlite-cold.tgz`, `k8s-dqlite.old/`.
Not rehearsed. Outline, on every node: stop the control plane and `k8s.etcd` (disable it), move
`k8s-dqlite.old` back to `/var/snap/k8s/common/var/lib/k8s-dqlite`, restore `args/kube-apiserver`
from `args.tgz`; on one node set `datastore.type` back to `k8s-dqlite` with `k8sd sql`
(restore the `k8s-dqlite-*` fields from `k8sd.tgz`); `snap start --enable k8s.k8s-dqlite`,
restart k8sd. Writes made after the migration are lost, and clients may need restarting because
the revision goes backwards.

## Clean-up once you are happy

`/root/dqlite2etcd/` on each node contains private keys (`pki/`), the full key dump (`dump/`,
includes Secrets) and the old datastore. Remove it when rollback is no longer wanted.

## Rehearsing on a scratch cluster

```bash
juju deploy ch:k8s k8s-scratch --channel 1.35/stable --base ubuntu@24.04 -n 3 \
  --constraints "cores=2 mem=4G root-disk=30G" --config bootstrap-datastore=dqlite
# wait for active/idle, create some test objects, then run the procedure with APP=k8s-scratch
```
