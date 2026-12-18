# Observability

Metrics, logs, and alerting are handled by [kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack) (Prometheus + Alertmanager + Grafana + node-exporter + kube-state-metrics) plus [Loki](https://grafana.com/oss/loki/) + [Grafana Alloy](https://grafana.com/docs/alloy/latest/) for log aggregation — all installed via Tofu (`tofu/modules/observability/main.tf`), not GitOps, same reasoning as `backup`/`keycloak-infra`: their configuration is expressed entirely through Helm chart values, not a separate hand-rolled object.

---

## Why a separate unit

`observability` sits alongside `backup`/`keycloak-infra` in the Terragrunt dependency graph (`core-addons` → {`backup`, `keycloak-infra`, `observability`} → `keycloak-realm`) rather than folding into `core-addons` — nothing downstream depends on its outputs, and it's a distinct operational concern, the same reasoning that already kept `backup` and `keycloak-infra` split out. See [Terragrunt Units](./terragrunt-units.md) for the full unit layout.

## What's deployed

- **Prometheus** (via the Prometheus Operator) scrapes cluster/node metrics and evaluates alerting rules. Retention is 15 days on a 20Gi NFS-backed PVC.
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
- **Loki**, deployment mode `SingleBinary` (the chart's own term for what's now generally called "Monolithic" mode) — right-sized for homelab log volume, storing chunks on a 20Gi NFS-backed PVC rather than requiring an S3-compatible backend.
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
