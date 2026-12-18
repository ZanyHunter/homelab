# Automated Talos and Kubernetes Upgrades (tuppr)

[tuppr](https://tuppr.home-operations.com) (home-operations, AGPL-3.0, pre-1.0) is a controller that rolls Talos and Kubernetes upgrades from custom resources, so a version bump is a pull request instead of a `talosctl` session (#156). It lives in `apps/tuppr/` and is synced by Argo CD like any other app. The manual route in [Upgrade Talos and Kubernetes](../guides/upgrade-talos-and-kubernetes.md) stays as the break-glass path: tuppr cannot help when the API server is down.

## What a version bump does

The two upgrade resources are in `apps/tuppr/overlays/prod/upgrades.yaml`:

| Resource | Field | Rolls |
| --- | --- | --- |
| `TalosUpgrade/cluster` | `spec.talos.version` | every node, one at a time, control planes always alone |
| `KubernetesUpgrade/kubernetes` | `spec.kubernetes.version` | the control plane and kubelets (`talosctl upgrade-k8s`), no reboot |

Both hold the version the nodes run now, so merging tuppr itself changes nothing. **Merging a PR that changes either version is the go-ahead**: Argo CD applies it within minutes, tuppr waits for the maintenance window (Saturday 10:00 America/New_York, four hours, in the same file), then health-checks, silences the expected alerts and upgrades node by node. Never put one of those two version fields into an unrelated PR, and do not merge such a PR without the operator's go-ahead.

Per node tuppr health-checks, drains (`waitForVolumeDetach: true` waits for the Ceph RBD volumes to detach before the reboot), runs `talosctl upgrade --image …` in a Job, waits for the node to come back `Ready` on the new version, and only then takes the next node. A `TalosUpgrade` and a `KubernetesUpgrade` never run at the same time: the second waits in `Pending`.

### What tuppr does not do for you

- **It does not take backups or etcd snapshots.** Before merging a bump: a fresh Velero backup `Completed` (the health checks only refuse to start while one is running), and for a minor version an etcd snapshot (`talosctl -n <cp> etcd snapshot`) copied off this machine.
- **It does not know about the add-on prerequisites** in the guide's "Prerequisites per Kubernetes step" table (cert-manager, Argo CD). Check them before bumping `KubernetesUpgrade`.
- **It does not update Tofu.** After a Kubernetes upgrade, set `cluster.kubernetes_version` in `tofu/live/prod/env.hcl` to the new version (the same PR can do it, but do not `terragrunt apply` `talos-cluster` until the roll has finished, or the apply pushes the new component images before the nodes are ready for them).
- **The first sentence of the guide still applies: one minor at a time.** The admission webhook rejects a Talos target the nodes cannot be upgraded to directly, and a Talos release that does not support the Kubernetes version the nodes run, but only for Talos releases its own table knows (the webhook warns when the target is newer than the controller). Read the release notes of the controller itself when you bump `apps/tuppr` across a Talos minor.

## Moving parts

```text
PR bumps a version
  -> Argo CD syncs apps/tuppr
  -> TalosUpgrade / KubernetesUpgrade
  -> tuppr controller  --silence-->  Alertmanager
                       --Job (talosctl)-->  Talos API :50000 on each node
                                            (os:admin certificate from the talos.dev ServiceAccount)
```

- **Namespace `tuppr`** (`restricted` PSA, default-deny NetworkPolicies). The directory name is the namespace name and the namespace is the trust boundary: the control-plane machine config (`tofu/modules/talos-cluster/control-plane.yaml.tftpl`) lets `talos.dev` `ServiceAccount` objects in **this namespace only** obtain an `os:admin` Talos API certificate. Anything that can create such an object there, or read its `tuppr-talosconfig` Secret, can wipe nodes. Nothing else may run in `tuppr`.
- **The credential.** The chart creates `ServiceAccount/tuppr-talosconfig` (`talos.dev/v1alpha1`); a control plane turns it into the Secret the controller and the upgrade Jobs mount. The feature is enabled on control planes only (Talos rejects it on workers); every node's API accepts a certificate the Talos CA signed, which was checked against all three workers. The certificate (`O=os:admin`) lives six hours and Talos renews it when one hour is left; the controller re-reads the mounted file after a failed call.
- **Controller RBAC is narrowed.** The chart default lets the controller read every resource in the cluster, Secrets included. `rbac.healthCheckRules` in `chart-values.yaml` limits that to what the health checks read: Velero backup locations and backups, and Argo CD applications.
- **Webhook.** `ValidatingWebhookConfiguration/tuppr-validating-webhook` (fail closed) checks `TalosUpgrade`/`KubernetesUpgrade` on create and update. The controller creates and rotates the webhook certificate itself and patches the CA bundle into the webhook configuration; there is no cert-manager involvement. While the controller is down the two resources cannot be edited, which blocks a bump PR from syncing, never a running upgrade.
- **Health checks** (CEL, evaluated before each node): on top of tuppr's built-in gate (node `Ready`, Talos `MachineStatus` running, etcd one voting member per control plane with no errors), Velero's default backup location is `Available`, no Velero backup is running, and every Argo CD application is `Healthy`. A failing check never fails the run, it parks it in `HealthChecking` until the check passes, so a permanently unhealthy application blocks upgrades and shows as a run stuck in `HealthChecking` (the chart's `TalosUpgradeStuck` alert fires after an hour). A bump merged on a Monday sits in phase `MaintenanceWindow` until Saturday (`kubectl get talosupgrade` shows it, no alert fires for that wait); a run outside its window does not touch a node, so the first time tuppr reads every node is when the window opens.
- **Silences.** The controller holds an Alertmanager silence (`kube-prometheus-stack-alertmanager`, 25-minute lease re-extended while the run is active, capped at `maxDuration: 90m`) for the alerts that fire during every node reboot here: the pod/replica/rollout alerts seen during the 2026-12-18 node rolls plus node and target down. The list is in `upgrades.yaml`. Once a run ends the silence expires after a five-minute tail, and a run that stays active past `maxDuration` stops extending it, so a real failure pages normally.
- **Monitoring.** `ServiceMonitor` and `PrometheusRule` from the chart (labelled `release: kube-prometheus-stack` so this Prometheus selects them) give `TalosUpgradeFailed`, `*Stuck`, `TupprUpgradeBlocked` and `TupprOperatorAbsent`. They need the Prometheus Operator CRDs, which `observability` installs; on a from-scratch apply Argo CD retries the sync until they exist.
- **Image.** The controller image is pinned by digest, which the chart's release pipeline fills in. The Job image (`ghcr.io/siderolabs/talosctl`) is auto-detected by the controller.

## Where this differs from the plan in #156

- **`machine.install.image` is not set.** The nodes' machine config still names `ghcr.io/siderolabs/installer:v1.10.0`, and `talosctl upgrade --image` does not change it. tuppr does not need it changed: when the install image is the generic installer it reads the node's runtime schematic (the `ExtensionStatus` entry, `ce4c9805…`) and builds `factory.talos.dev/nocloud-installer/ce4c9805…:<version>` itself (`buildTalosUpgradeImage` in tuppr's `internal/controller/talosupgrade/upgrade.go`). The Job's `--image` argument shows the image it used (`kubectl -n tuppr get job -o yaml`). After each node's upgrade tuppr writes the installer it used into that node's `machine.install.image` (`syncNodeInstallImage`, a no-reboot apply of the node's own config), so the live value will start to differ from what Tofu renders. `terragrunt plan` does not see that, and a later `talos-cluster` apply puts the generic installer back, which is harmless because tuppr re-derives the image from the runtime schematic on every run. Reconciling `install.image` and the stale Tofu schematic (`3d045caf…`, with `nut-client`) stays on the list in the guide's "After the last hop".
- **Control planes only** for `kubernetesTalosAPIAccess`: tuppr's requirements page says every node, Talos 1.14.8 answers `can only be enabled on control plane machines` on a worker.
- **Namespace `tuppr`, not `system-upgrade`**, because this repo's app directory name is its namespace.

## Re-rendering the chart

The chart is a pinned `helm template` render committed as static YAML (`apps/tuppr/base/tuppr.yaml`, CRDs in `crds.yaml`), the same choice as [Immich](./immich.md#the-chart-rendered-once-committed-as-static-yaml). To move to a new chart version, from `apps/tuppr/base/`:

```bash
V=0.5.17   # chart version; appVersion is the controller image tag
helm show crds oci://ghcr.io/home-operations/charts/tuppr --version $V | sed '/^Pulled: /d;/^Digest: /d' > crds.yaml
{ sed -n '1,5p' tuppr.yaml
  helm template tuppr oci://ghcr.io/home-operations/charts/tuppr --version $V --namespace tuppr -f chart-values.yaml | sed '/^Pulled: /d;/^Digest: /d'
} > tuppr.yaml.new && mv tuppr.yaml.new tuppr.yaml
$EDITOR tuppr.yaml   # the version in the header comment
git diff --stat . && kubectl kustomize ../overlays/prod > /dev/null
```

Read the chart's and the release's notes first, diff the CRDs (a schema change can invalidate the two resources in `upgrades.yaml`), and check that `rbac.healthCheckRules` still covers what the CRs' health checks read. `TalosUpgrade`'s CRD is about 380 KB, over the size a client-side apply can annotate, so `kustomization.yaml` marks both CRDs `ServerSideApply=true`.

## Operating it

```bash
kubectl get talosupgrade,kubernetesupgrade                     # phase, current node
kubectl describe talosupgrade cluster                          # events, failing health checks
kubectl -n tuppr logs deploy/tuppr -f
kubectl -n tuppr get jobs,pods
kubectl annotate talosupgrade cluster tuppr.home-operations.com/suspend="true"   # pause; "suspend-" resumes
kubectl annotate talosupgrade cluster tuppr.home-operations.com/reset="$(date)"  # retry a Failed run
kubectl -n tuppr scale deploy/tuppr --replicas=0               # emergency stop (Argo CD will scale it back: pause the app first)
```

Argo CD self-heals the two resources' specs, so a change to `spec` made with `kubectl` is reverted within seconds; change them in git. The `suspend` and `reset` annotations are not in git and survive.

A failed run is terminal (`Failed`) until reset or until `spec` changes. A node that does not come back is the same situation as in the manual runbook: `talosctl -n <ip> rollback`, and the guide's "Rollback" section.

## Verification record

Filled in as the pieces were proven on the live cluster.

- Control-plane config (`talosctl apply-config --dry-run`, 2026-12-18): applies without a reboot on all three control planes; rejected on a worker. Applied by `terragrunt apply` the same day: no node rebooted, `serviceaccounts.talos.dev` appeared a minute later.
- Argo CD first sync (2026-12-18): `Synced`/`Healthy` on the first attempt, no resource drifted, so no `ignoreDifferences` is needed for the controller-managed webhook certificate Secret or the CA bundle (both were populated by the controller within seconds).
- Both upgrade resources were admitted through the webhook and sit in phase `MaintenanceWindow`; `tuppr_maintenance_window_next_open_timestamp` is 2026-12-19T15:00:00Z (Saturday 10:00 EST). The Prometheus target is `up` and the eight alert rules load healthy.
- Worker access (2026-12-18): `talosctl get machinestatus` with the credential from the `tuppr-talosconfig` Secret succeeded against all three control planes' and all three workers' Talos API.
- Not yet seen: a node roll, the Alertmanager silence being created, the health checks evaluating (they run when the window first opens), and the credential's first renewal (due about 00:10Z on 2026-12-19, before that window).
