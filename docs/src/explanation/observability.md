# Observability

Metrics, logs, and alerting are handled by [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack) (Prometheus + Alertmanager + Grafana + node-exporter + kube-state-metrics) plus [Loki](https://grafana.com/oss/loki/) + [Grafana Alloy](https://grafana.com/docs/alloy/latest/) for log aggregation — all installed via Tofu (`tofu/modules/observability/main.tf`), not GitOps, same reasoning as `backup`/`keycloak-infra`: their configuration is expressed entirely through Helm chart values, not a separate hand-rolled object.

---

## Why a separate unit

`observability` sits alongside `backup`/`keycloak-infra` in the Terragrunt dependency graph (`core-addons` → {`backup`, `keycloak-infra`, `observability`} → `keycloak-realm`) rather than folding into `core-addons` — nothing downstream depends on its outputs, and it's a distinct operational concern, the same reasoning that already kept `backup` and `keycloak-infra` split out. See [Terragrunt Units](./terragrunt-units.md) for the full unit layout.

## What's deployed

- **Prometheus** (via the Prometheus Operator) scrapes cluster/node metrics and evaluates alerting rules. Retention is 15 days on a 20Gi NFS-backed PVC (about 11 GB used; see [Storage](#storage-why-prometheus-and-loki-stay-on-nfs)).
- **Alertmanager** routes firing alerts to a Discord webhook.

**Grafana** (`admin` / a Tofu-generated password in the `grafana-admin-credentials` Secret, `monitoring` namespace). Ships with the chart's own default dashboards for cluster and node metrics — no dashboard JSON authored in this repo. Reachable at:

{{#tabs global="domain" }}
{{#tab name="Production" }}
`https://grafana.thepugh.family`
{{#endtab }}
{{#tab name="Development" }}
`https://grafana.dev.thepugh.family`
{{#endtab }}
{{#endtabs }}

- **node-exporter** and **kube-state-metrics** — bundled with the chart, give node-level and Kubernetes-object-level metrics respectively.
- **Loki**, deployment mode `SingleBinary` (the chart's own term for what's now generally called "Monolithic" mode) — right-sized for homelab log volume, storing chunks on a 20Gi NFS-backed PVC (see [Storage](#storage-why-prometheus-and-loki-stay-on-nfs)) rather than requiring an S3-compatible backend.
- **Grafana Alloy**, a DaemonSet on every node (including control planes — see "Talos control-plane taint" below) shipping every pod's container logs into Loki, labeled by namespace/pod/container. The current, maintained log-shipping agent — Promtail is deprecated upstream.

## Alerting: what's covered, and where it goes

Node down/not-ready, pod crash-looping, and PVC-nearly-full are already covered by kube-prometheus-stack's own bundled default alert rules (`defaultRules.create`, on by default) — no extra work needed for those. Four more are added explicitly via the chart's `additionalPrometheusRulesMap` value:

- **`CertManagerCertificateExpiringSoon`** — fires when any cert-manager-managed certificate is within 7 days of expiry.
- **`VeleroBackupStale`** — fires when a Velero schedule hasn't produced a successful backup in the last ~28 hours (a buffer past the daily 03:00 schedule — see [Backup and Restore](./backup-and-restore.md)).
- **`KubeClientCertificateExpiration`** (warning under 7 days, critical under 24 hours) — replaces the chart's own rule of that name, which is switched off via `defaultRules.disabled`. The stock rule fires when 1% of apiserver requests in 5 minutes carry a certificate with under a day left, and Talos's own controllers (the `admin` identity with user agent `Talos`, patching Node objects after a boot) present a certificate that never has more than 30 minutes left, so every node reboot paged as critical (2026-12-18). The replacement counts only requests whose certificate has between 30 minutes and the threshold left; kubelet and component certificates rotate themselves, and the real kubeconfig certificates were all 180+ days from expiry that day.
- **`RBDDeviceIOStalled`** — fires when a kernel RBD device on a node has I/O in flight and zero completions for 15 minutes. Stalls of 5 to 6 minutes happen several times a day and are tolerated (see [Ceph-Backed Storage](./ceph-backed-storage.md)), so this only flags the rare longer ones.

Every alert (aside from the chart's always-firing `Watchdog` heartbeat, deliberately routed to a `null` receiver) routes to a **Discord** webhook, configured via `alertmanager.config` in `tofu/modules/observability/main.tf`'s `helm_release.kube_prometheus_stack`. The webhook URL lives encrypted at `discord_alert_webhook` in `tofu/secrets.enc.yaml` — see "Secrets management" in `CLAUDE.md`.

### Why cert-manager/Velero don't get a `ServiceMonitor`

The obvious way to add a new scrape target to a Prometheus-Operator-managed Prometheus is a `ServiceMonitor` custom resource. That would mean creating one in `core-addons` (for cert-manager) and `backup` (for Velero) — but a `ServiceMonitor` needs the Prometheus Operator's CRDs to already exist, and `core-addons`/`backup` apply *before* `observability` in the Terragrunt DAG. That's a real ordering conflict, not a cosmetic one.

Instead, both cert-manager and Velero already expose Prometheus-annotation-style metrics (`prometheus.io/scrape`/`.../port`/`.../path` pod annotations) by default in their own charts — no values change needed on their side. `tofu/modules/observability/main.tf` picks those up via `prometheus.prometheusSpec.additionalScrapeConfigs`, a plain scrape-config addition rendered by the *same* `helm_release` as the Prometheus Operator CRDs themselves — no separate custom resource, no ordering risk. The two new alert rules above use the same reasoning: `additionalPrometheusRulesMap` is rendered by that same `helm_release`, unlike a standalone `PrometheusRule`.

tuppr (the Talos/Kubernetes upgrade controller, `apps/tuppr/`) is the exception and ships a real `ServiceMonitor` and `PrometheusRule`: it is GitOps-managed, so on a live cluster Argo CD syncs it long after the Prometheus Operator CRDs exist (on a from-scratch apply its sync retries until they do). Both carry `release: kube-prometheus-stack`, the label this Prometheus selects on, and `allow-scrape-targets-egress` above lets Prometheus reach it on 8081. See [Automated Talos and Kubernetes Upgrades](./tuppr.md).

### Talos control-plane taint

Talos control-plane nodes carry a `NoSchedule` taint, and neither the node-exporter subchart nor the Alloy chart tolerate it by default — without an explicit toleration, both DaemonSets would silently skip 3 of this cluster's 6 nodes. `tofu/modules/observability/main.tf` adds a blanket `{ operator = "Exists", effect = "NoSchedule" }` toleration to both.

### kube-proxy/scheduler/controller-manager scrape targets

kube-prometheus-stack's default scrape jobs for `kube-proxy`, `kube-scheduler`, and `kube-controller-manager` assume kubeadm-style exposure — each component's metrics port reachable directly on the node's host IP. Talos binds these to loopback only, so all three came up as permanently `connection refused` targets (and a permanently-firing `TargetDown` alert) the first time this was tested against the real cluster. Rather than chasing Talos-side metrics exposure for three components this repo doesn't otherwise need visibility into, `kubeControllerManager`/`kubeScheduler`/`kubeProxy` (and their matching `defaultRules.rules` alert groups) are disabled in `tofu/modules/observability/main.tf`.

### Loki's chunks-cache defaults to an 8Gi memory request

Loki's `chunksCache` (an optional memcached-based query-performance cache, enabled by default) requests `allocatedMemory: 8192` — sized for a much larger deployment than any single worker had on the original 4GB-RAM-per-node cluster, leaving `loki-chunks-cache-0` permanently `Pending` ("Insufficient memory" on all 6 nodes) on the first real apply. Same class of oversized-chart-default problem already hit with MinIO ([Backup and Restore](./backup-and-restore.md)).

`allocatedMemory` turned out to be an independently tunable number, not an enabled/disabled-only toggle, and workers were later resized to 16GB (see `node_resources` in `env.hcl`) — so both `chunksCache` and `resultsCache` are enabled at `allocatedMemory: 512` (512MB) rather than left off, giving real query-caching benefit at a size this log volume actually needs.

### Helm never upgrades the Prometheus Operator CRDs

The chart ships its CRDs in a `crds/` directory, which Helm only installs on first install — a `helm_release` version bump leaves the `monitoring.coreos.com` CRDs at whatever version was current at install time, while the operator and Prometheus/Alertmanager resources move on. Before applying the `observability` unit with a new `kube_prometheus_stack` pin, apply the target chart's CRDs server-side (they are too large for client-side apply):

```bash
helm pull prometheus-community/kube-prometheus-stack --version <new-version> --untar --untardir /tmp/kps
kubectl apply --server-side --force-conflicts -f /tmp/kps/kube-prometheus-stack/charts/crds/crds/
kubectl get crd prometheuses.monitoring.coreos.com -o jsonpath='{.metadata.annotations.operator\.prometheus\.io/version}'
```

`--force-conflicts` is needed because Helm and `kubectl` share field ownership of the CRDs. The printed version must equal the operator version the chart ships (`helm show chart` → `appVersion`).

### Loki's open-source chart moved to `grafana-community`

Since March 2026 the `grafana/loki` chart (versions 7.x) in `https://grafana.github.io/helm-charts` is maintained for Grafana Enterprise Logs only, and its default image tag stays at an old Loki version (7.7.0 still pins `grafana/loki:3.6.11` while its `appVersion` says 3.6.20). The open-source chart continues at `https://grafana-community.github.io/helm-charts` (forked from 6.55.0, so its major numbers are far ahead), which is where `helm_release.loki` pulls from. Its majors are frequent and each carries upgrade notes in the chart README, so read them before moving `chart_versions.loki` across a major.

## Storage: why Prometheus and Loki stay on NFS

Prometheus's upstream documentation says its TSDB does not support NFS, and Prometheus, Loki and Grafana all use the default `nfs-prod` StorageClass. Ceph RBD (`ceph-rbd-prod`) was evaluated as the alternative on 2026-12-29 and **rejected: Prometheus and Loki stay on NFS.** No Tofu change was made. The numbers below come from Prometheus itself and Loki, over the 15 days it holds (2026-12-14 to 2026-12-29, all times UTC).

### Evidence

| Signal | NFS (`nfs-prod`, TrueNAS) | Ceph RBD (`ceph-rbd-prod`) |
| --- | --- | --- |
| Stalls that hurt Prometheus | 3 in 15 days (12-16 13:14, 12-27 08:39, 12-28 22:49), each a gap of 153 to 187 s in every scrape target; 12-28 had a second 83 s gap after the restart. About 9.8 minutes of missing samples in total, 0.045% of the window | Not measured on Prometheus. Device-level stalls (I/O in flight, zero completions for at least 1 minute) on the workers: 137 episodes across the three workers, 100 of them 3 minutes or longer, longest 25 minutes; about 9 a day since 12-21 |
| Time stalled | About 0.05% | Per worker over 15 days: `k8s-node-00` 473 min (2.2%), `k8s-node-01` 98 min (0.46%), `k8s-node-02` 72 min (0.34%). Average about 1%, which is roughly 20 times the NFS figure and 50 times it on `k8s-node-00`, where Prometheus runs today |
| Restarts | 3 in-place restarts of the `prometheus` container in 15 days (12-16, 12-27, 12-28), each right after one of the gaps above and all under the operator's default 3 s probe, so consistent with liveness kills; the termination reason is gone with the replaced pod. None since the 5-minute probe window of 4e3bf4a went live (pod started 12-28 23:42) | Not applicable; the rule in `CLAUDE.md` would need a probe window of at least 30 minutes, longer than the longest observed stall (25 minutes) |
| Corruption | `prometheus_tsdb_wal_corruptions_total`, `compactions_failed_total`, `head_truncations_failed_total`, `checkpoint_creations_failed_total`, `reloads_failures_total`: all 0 over 15 days | Not applicable |
| TSDB speed | WAL fsync mean 74 ms (worst 5-minute mean 0.40 s); compaction mean 7.6 s, p99 31 s, 258 of 259 compactions under 32 s; head GC mean 55 ms; WAL replay after a restart at most 36 s | Not measured |
| Loki | 3 episodes of `POST /loki/api/v1/push` 500s with 5 s `DeadlineExceeded` at 12-16 13:15 to 13:20, 12-27 08:40 to 08:45 and 12-28 22:50 to 22:55, the same minutes as the Prometheus gaps; no Loki or Grafana container restarts in 15 days | Not measured |

How the evidence reads:

- **The NFS stalls are shared, not node-local.** On 12-27 and 12-28 Prometheus ran on `k8s-node-00` and Loki on `k8s-node-02`, yet both stalled in the same minutes. Nothing else visible failed: a search of every namespace's logs for timeout and stale-handle messages in those windows is dominated by `loki-0` and its canaries (20 or more matching lines each; every other pod 8 or fewer). The cause is on the TrueNAS side or the path to it, and it is rare.
- **None of the three coincided with an RBD stall.** No RBD episode overlapped any of the three NFS events by -5 to +15 minutes, so the two failure modes are independent.
- **The stalls are short against the probe, long against the old probe.** Each event is around 3 to 5 minutes, which is why the default probe restarted Prometheus three times and the 5-minute window from 4e3bf4a should usually ride them out. Each kill costs a restart, a WAL replay of at most 36 s, and a short scrape gap; no data was lost beyond that.
- **RBD stalls are more frequent and longer.** Prometheus is also the component that raises `RBDDeviceIOStalled`, so a stall that blocks it blinds the alert that would report it. `RBDDeviceIOStalled` (15-minute rule) has never fired in the window; its pending state reached 8 device series after the rule was added.
- **Loki would lose logs.** Alloy's default push retries give up after roughly 8 to 9 minutes of backoff [INFERENCE: chart defaults not re-checked], and device-level RBD stalls of 10 minutes or more happened 33 times in 15 days. On NFS, Alloy retried through every stall and no stall-related drops show in its logs; the steady `no retries left, dropping data` lines until 12-19 (about 175 an hour, none since) are rejected out-of-order entries from ceph-csi, not storage.
- **The upstream "no NFS" rule is not showing up as a problem here.** There are no WAL corruptions or failed compactions, and the TSDB is small (150,000 head series, 11.3 GB in total: 10.7 GB blocks, 0.46 GB WAL, 0.11 GB head chunks).
- **Not measured, so not claimed.** How Prometheus would behave on a stalled RBD volume was not tested; the RBD column is the stall frequency of the devices, an upper bound on exposure, since a stalled `write()` to the page cache does not always block. The `node_nfs_*` metrics only have about 9 hours of history, so NFS retransmissions give no signal.

### Decision

- **Prometheus stays on `nfs-prod`.** Moving it would trade about 3 short stalls per 15 days for several multi-minute stalls a day, to satisfy an upstream recommendation whose failure mode (corruption) has not been observed. The 5-minute probe window already covers the NFS stalls seen.
- **Loki stays on `nfs-prod`** (and Grafana, 2Gi, which has not restarted).
- **No `retentionSize` and no PVC resize.** On NFS the PVC size is not enforced: `kubelet_volume_stats_*` for all three monitoring PVCs reports the whole TrueNAS dataset (about 1.41 TB, 962 GB used), so the 20Gi is nominal and `KubePersistentVolumeFillingUp` on these PVCs tracks the NAS, not Prometheus. Actual use is 11.3 GB for 15 days of retention; watch NAS capacity rather than this PVC.
- **Velero:** metrics and logs need no `backup.velero.io/backup-volumes` annotation even on a Ceph volume: history is not disaster-recovery-critical (see "Restoring into a fresh cluster" below), so a Ceph-backed Prometheus would be a deliberate exception to the standing annotation rule.

### Revisit when

- A Prometheus or Loki restart or gap appears that is not explained by a node reboot, or any WAL corruption or failed compaction counter moves.
- NFS stalls exceed the 5-minute probe window.
- RBD stalls stop being a daily event (the cause is in #165).

Re-run these against Prometheus (`kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090`):

```promql
changes(process_start_time_seconds{job="kube-prometheus-stack-prometheus",container="prometheus"}[15d])
increase(prometheus_tsdb_wal_corruptions_total[15d]) + increase(prometheus_tsdb_compactions_failed_total[15d])
histogram_quantile(0.99, sum by (le) (rate(prometheus_tsdb_compaction_duration_seconds_bucket[15d])))
prometheus_tsdb_storage_blocks_bytes + prometheus_tsdb_wal_storage_size_bytes + prometheus_tsdb_head_chunks_storage_size_bytes
```

For scrape gaps, fetch `up{job="kube-prometheus-stack-prometheus"}[15d]` and look for neighbouring samples more than 75 s apart. For Loki, query its own logs in Grafana: `{namespace="monitoring",pod="loki-0"} |= "POST /loki/api/v1/push" |= "(500)"`.

### If the decision is ever reversed (not exercised)

The Prometheus Operator cannot change a `volumeClaimTemplate` in place, and an existing PVC of the same name is reused whatever StorageClass the template names (see [Migrate Storage to Ceph](../guides/migrate-storage-to-ceph.md)), so a move is a manual cutover plus one `observability` apply:

1. Add a `ceph_storage_class_name` variable to `tofu/modules/observability`, wired from `core-addons`' `ceph_rbd_storage_class_name` output the way `keycloak-infra` and `backup` receive it, and use it in `storageSpec`. Set `retentionSize` to about 80% of the new PVC, and raise the Prometheus liveness window to at least 30 minutes (`failureThreshold = 180` at `periodSeconds = 10`) per the Ceph rule in `CLAUDE.md`.
2. Set the old PV's reclaim policy to `Retain`, scale Prometheus to 0 with `kubectl -n monitoring patch prometheus kube-prometheus-stack-prometheus --type merge -p '{"spec":{"replicas":0}}'` (a clean shutdown leaves the WAL intact), and delete the old PVC.
3. Create a PVC with the exact StatefulSet name (`prometheus-kube-prometheus-stack-prometheus-db-prometheus-kube-prometheus-stack-prometheus-0`) on the Ceph class, and copy the retained volume's contents into it with a temporary pod running as uid 1000 with `fsGroup` 2000 (the Prometheus pod's own security context). Skipping the copy loses the history; a restore of metrics and logs from backup is not possible, since neither is backed up.
4. Run `terragrunt apply` in `tofu/live/prod/observability`. The plan should show only `helm_release.kube_prometheus_stack` updating in place (`storageClassName`, `retentionSize`, probe values); the operator then recreates the StatefulSet and binds the pre-created PVC.
5. Rollback: revert the change, apply, scale back as above onto a new NFS PVC, and copy the data back from the Retained PV, which is why step 2 sets `Retain` and the old PV should be deleted only after a week of clean running.

## Verifying it's actually working

```bash
kubectl -n monitoring get pods
```

Everything (`kube-prometheus-stack-*`, `loki-0`, `alloy-*` DaemonSet pods) should be `Running`, with one `alloy` pod per node (6 total).

- **Metrics**: open Grafana, check the built-in "Kubernetes / Compute Resources / Cluster" and "Node Exporter / Nodes" dashboards show real data. In Prometheus's own UI (`kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090`) under Status → Targets, the `cert-manager` and `velero` jobs should both show `UP`.
- **Logs**: in Grafana, Explore → Loki datasource, query `{namespace="monitoring"}` (or any known namespace) and confirm real log lines come back.
- **Alerting**: the real bar, not just "the rule exists" — deliberately trigger a firing alert (e.g. scale a Deployment covered by a default rule to 0 replicas, or temporarily break a scrape target) and confirm it lands in the configured Discord channel within its `group_wait`/`repeat_interval` window.

## Restoring into a fresh cluster

Same shape as every other add-on unit: `terragrunt run --all apply` after a full destroy (or onto new hardware) recreates the `observability` unit from scratch — a fresh Prometheus/Loki with empty history, since neither is covered by Velero's object-level backups (see [Backup and Restore](./backup-and-restore.md)) or has any external persistence beyond its own NFS-backed PVC. That's an accepted tradeoff: historical metrics/logs aren't disaster-recovery-critical the way the workloads they observe are.
