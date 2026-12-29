# Run a Restore Drill

`scripts/restore-drill.sh` restores the newest suitable Velero backup of an app into a throwaway `drill-<app>` namespace, checks that the data in it is usable, prints a PASS/WARN/FAIL table and deletes everything it created. It covers every namespace that has a pod annotated `backup.velero.io/backup-volumes` (15 namespaces, 17 volumes today).

The script has been dry-run against prod only. Nobody has executed it yet; the first `--execute` run is the real test of this guide, so correct this page with what that run shows.

## When to run it

- Before trusting a change to the backup path: Velero, Garage, kopia, the node-agent, the Ceph CSI driver, or a Talos/Kubernetes upgrade.
- After onboarding an app with a Ceph-backed volume (does the new annotation actually produce a restorable backup?).
- Every few months, so that "backups are `Completed`" keeps meaning "backups restore".

Run it from your own shell with the prod `kubectl` context active. It needs `kubectl`, `velero`, `jq`, `awk`, `column`, `flock` and `timeout`; `mise install` provides the first two at the pinned versions.

## What it proves, and what it does not

| Proves | Does not prove |
| --- | --- |
| The backup tarball can be downloaded from Garage and a Velero restore of the namespace completes | That the live app boots on the restored data (apps are deliberately never started, see below) |
| Every `PodVolumeBackup` of the namespace has a kopia snapshot that restores (`PodVolumeRestore` count equals `PodVolumeBackup` count) | Restoring a whole cluster or a namespace in place over live data |
| Postgres starts on the restored data directory and every table of the live database exists in it with a plausible number of rows | Anything about NFS-backed data: Immich's library, Paperless's documents, Matrix media and Pinchflat/Jellyfin media are protected by the NAS, not by Velero, and the drill recreates those volumes empty |
| File volumes restore with the byte count the backup recorded, are readable by the app's own uid, and every SQLite file passes `PRAGMA integrity_check` | Application-level consistency (a file-level snapshot of a live SQLite or Postgres directory is crash-consistent at best; the checks below detect corruption, not lost transactions) |
| The restore works with the repository, credentials and Garage as they are today | Disaster recovery onto new hardware (see [Deploy From Scratch](./deploy-from-scratch.md)) |

## Run it

Always start with the dry run, which only issues read-only `kubectl get` calls and prints the plan per app:

```bash
scripts/restore-drill.sh --all
```

Then drill one low-risk app for real. `lubelogger` has a 10 KB volume and no database:

```bash
scripts/restore-drill.sh --app lubelogger --execute
```

It prints the plan, asks you to type the context name (`--yes` skips this) and then runs. Expect a few minutes (estimate, see below). When that is `PASS`, try a Postgres app (`keycloak`, 70 MB), then everything:

```bash
scripts/restore-drill.sh --all --execute
```

`--all` drills one namespace at a time, cleaning up before it starts the next, so at most one app's volumes exist at once. `--backup <name>` pins a backup instead of the newest suitable one (single `--app` only). Knobs, all environment variables: `DRILL_RESTORE_TIMEOUT` (default 5400 s), `DRILL_POD_TIMEOUT` (1800 s), `DRILL_CLEANUP_TIMEOUT` (1800 s), `DRILL_FILE_TOLERANCE_PCT` (10), `DRILL_ROW_TOLERANCE_PCT` (25), `DRILL_CHECK_IMAGE`, `DRILL_HOLD_IMAGE`, `DRILL_DIAG_DIR`.

The pod timeouts are long on purpose: kernel RBD devices on the workers stall for up to about 24 minutes, roughly seven times a day (#165), and every drill volume is a freshly mapped RBD device. A stall during a drill shows up as a slow step, not a failure, unless it outlasts a timeout.

## How a restore is kept away from live state

The drill runs on the only cluster there is, so every restore is shaped to touch nothing outside `drill-<app>`.

| Hazard | Control |
| --- | --- |
| Restore into the wrong cluster | The script refuses unless the current context is `admin@prod` (`DRILL_CONTEXT`), `ceph-rbd-prod` exists, and the Velero `default` location is `Available` |
| Deleting something that is not a drill object | Everything created carries `homelab.drill=true`; the namespace must also match `drill-*`; every delete first re-reads that label and refuses otherwise |
| Same hostname, certificates, DNS | Ingresses, cert-manager `Certificate`/`Order`/`Challenge`, ExternalSecrets, Jobs, CronJobs, DaemonSets and NetworkPolicies are excluded from the restore, and the namespace is checked for them afterwards |
| Cluster-scoped objects | `--include-cluster-resources=false`: no PersistentVolume, ClusterRole or Namespace object is restored. PVCs have `spec.volumeName` stripped by a Velero resource modifier, so each one provisions a fresh volume |
| The live NFS volumes (Jellyfin's media library, Pinchflat's downloads) | Both are static NFS PVs. Their PVCs are rewritten to an empty 1 Gi volume on the default `nfs-prod` class, so a drill pod can never mount `/mnt/Main/jellyfin-media`. After the restore the script fails the run if any PV with an in-tree NFS path is bound into a `drill-*` namespace |
| `LoadBalancer` Services (MetalLB addresses) | The app is refused if its live namespace has one. None of the 15 do today (only ingress-nginx and LiveKit have) |
| An app starting on restored data and talking to live services (Keycloak joining the live cluster, changedetection.io sending notifications) | Only Postgres pods run. Annotated app pods get an extra init container (`homelab-drill-hold`, the `pause` image) after Velero's `restore-wait`: the volume is restored, then the pod stops in `Init`. Every other pod gets an unusable `schedulerName`. A per-namespace `ValidatingAdmissionPolicy` is the hard guard: it denies any Pod create in the drill namespace that is not a Postgres pod, held, blocked or a drill checker, so a failed modifier produces a restore error instead of a running app |
| Argo CD adopting or pruning drill objects | The `argocd.argoproj.io/instance` label and tracking annotation are stripped from everything restored |
| Pod Security | The drill namespace copies the live namespace's `pod-security.kubernetes.io/*` labels |

NetworkPolicies are probably not enforced on this cluster (plain Flannel), so none of this relies on them; that is why the restored policies are excluded rather than trusted.

Before it restores anything the script creates the namespace and the policy, then proves the policy works with two server-side dry-run canary pods: an unlabelled pod must be denied, a `homelab.drill=true` pod must be admitted. If either canary fails, it stops with nothing restored.

## Reading the result

```text
APP         VOLUME                   KIND      RESULT  DETAIL
lubelogger  -                        restore   PASS    1/1 PodVolumeRestores Completed in 142s
lubelogger  lubelogger-data          files     PASS    9 files, 10194B restored vs 10194B in backup (0% off); sqlite 1 checked, 0 bad; unreadable 0
keycloak    data-keycloak-postgres-0 postgres  PASS    14 tables, rows drill/live 5120/5133
```

*(Illustrative layout, not output from a run.)* Every app gets a `restore` row (the Velero restore plus the `PodVolumeRestore` count) and one row per annotated volume.

- **PASS**: the check held.
- **WARN**: restored, but something could not be compared (live database unreachable) or a table's row count differs from live by more than `DRILL_ROW_TOLERANCE_PCT` (at least 20 rows), or a table is empty in the restore while live has rows. The backup is up to a day old, so small drift is normal, and a table that only started filling after the backup (an event log enabled that day, new sessions) is empty in the restore without any data lost; a large drift on a table that should be stable deserves a look.
- **FAIL**: the restore did not complete, `PodVolumeRestore` count did not match, a table is missing, the total row count is more than `DRILL_ROW_TOLERANCE_PCT` below live, a file volume is empty or differs from the bytes the backup recorded by more than `DRILL_FILE_TOLERANCE_PCT`, a SQLite file fails `integrity_check`, an unreadable file was found, or a safety check tripped. Exit status is 1 if any row is FAIL, 3 if cleanup did not finish.

Before cleanup, the script saves `velero restore describe --details`, the restore log, the `PodVolumeRestore` objects and the drill namespace's pods, PVCs and events to `./restore-drill-logs/` (gitignored). Read those first when something fails.

## Cost and duration

The drill creates, per app, the Ceph RBD volumes of the namespace at their live sizes (thin provisioned, so nothing like the nominal size is written; sizes are printed per app in the plan). Unannotated PVCs of the namespace are recreated empty too, including NFS ones such as Immich's 200 Gi library volume, which is only an empty directory. Largest data restores: Jellyfin's config volume (about 1.5 GB), Immich's Postgres (about 1.2 GB); everything else is below 100 MB.

[INFERENCE, not measured] A small app should take 5 to 10 minutes end to end (restore, a checker pod that pulls `python:3.13-alpine` on first use, deleting the namespace and the RBD image), Jellyfin and Immich 10 to 20, and `--all` roughly three hours before any RBD stall. Replace these with measured numbers after the first runs.

Running pods, Pending pods and `Init` pods in `drill-*` namespaces can trip the kube-prometheus-stack pod alerts and reach Discord; a silence on `namespace=~"drill-.*"` is your call.

## If it is interrupted, or cleanup fails

`Ctrl-C`, a terminated shell or a failed step runs the same cleanup as a normal finish: delete the Restore, the drill namespace, the modifier ConfigMap and the admission policy, and wait until the Ceph PVs behind the drill PVCs are gone. If the script itself was killed hard (`kill -9`, lost terminal), or it ends with `CLEANUP INCOMPLETE`:

```bash
scripts/restore-drill.sh --cleanup            # lists what carries homelab.drill=true
scripts/restore-drill.sh --cleanup --execute  # deletes it
kubectl get ns,pv | grep -i drill             # should print nothing
```

A namespace stuck `Terminating` is almost always a pod waiting for an RBD device to unmap; give it the stall time and re-run `--cleanup`. A PV that outlives its namespace is a leaked Ceph image: delete the PV only after confirming its claim was in a `drill-*` namespace.

Nothing the drill creates is cluster-wide except the `ValidatingAdmissionPolicy` and its binding (both labelled and named `homelab-drill-<app>-<run>`) and, if the cluster misbehaves, a stray PV. Nothing in a live namespace is ever written to; the only reads of live state are `get` calls, and `exec` of a read-only `psql` in the live Postgres pod for the row comparison.

## What could still go wrong

- **A Velero modifier fails silently.** Velero records a modifier error but still creates the object unmodified. The admission policy covers the pod rules. An unmodified PVC keeps its `spec.volumeName`, which names a PV already bound to a live claim, so it stays `Pending` instead of binding live data; the failure mode is a restore that hangs until `DRILL_RESTORE_TIMEOUT`, not a live-data hazard.
- **`add /spec/initContainers/1`** assumes `restore-wait` is at index 0 (true in Velero 1.18) and that a pod has an init-container list when Velero injected one. If either changes, the pod is rejected by the admission policy and the volume is reported missing.
- **Garage or Velero stalls** make the restore slow or hang until `DRILL_RESTORE_TIMEOUT`; the restore object is then deleted by cleanup, which does not stop a `PodVolumeRestore` already running on a node (it finishes into a volume that is being deleted).
- **Ceph load.** Provisioning, restoring and deleting RBD volumes adds to the stalls described in #165. Do not run it during an upgrade, a backup (03:00 UTC is 22:00 EST) or a Ceph rebalance.
- **Postgres crash recovery** on a copy of a live data directory can take minutes; a `FAIL` on readiness after `DRILL_POD_TIMEOUT` is a finding, not noise.
- **Live comparison is a read on prod.** The row comparison runs `select count(*)` per table in the live Postgres pod with `default_transaction_read_only=on`; on the larger Immich and Paperless databases it is a visible, brief load.
- **Same cluster, same secrets.** Restored Secrets (database passwords, OIDC client secrets, TLS keys) exist in the drill namespace for its lifetime. Anyone who can read secrets in `drill-*` can read them, as in the live namespace.
- **Not exercised in a drill:** apps booting, Ingress/DNS/OIDC login, NFS data, cluster-scoped objects, `--existing-resource-policy`.
