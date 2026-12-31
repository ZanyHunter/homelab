# Upgrade Talos and Kubernetes

The six nodes run **Talos v1.14.8** and **Kubernetes v1.36.8** (2026-12-18). They started on Talos v1.10.0 and Kubernetes v1.33.0 on 2026-12-17: Talos 1.10 had been out of community support since September 2025 and Kubernetes 1.33 reached end of life on 2026-06-28. This guide is the route they took and the break-glass route for later ones. From here on, routine upgrades are rolled by [tuppr](../explanation/tuppr.md) from a merged pull request (see "Routine upgrades" below); the `talosctl` and `kubectl` steps in this guide are what to run when tuppr cannot (API server down, controller broken) or when stepping through several minors by hand. Tofu never touches the running OS.

It is a sequence of hops, not one command. Talos only tests upgrades between adjacent minor releases, always from the latest patch of the current minor, and a Talos OS upgrade never upgrades Kubernetes; that is a separate step (`talosctl upgrade-k8s`).

## Read this first

- **`talos_version` in `env.hcl` is not the OS version.** It says `v1.12.0`, but the nodes were installed from `ghcr.io/siderolabs/installer:v1.10.0` (the provider defaults the install image to the version it embeds, and the template never sets `install.image`). `talos_version` only selects the machine-config contract and the ISO URLs. It never upgrades a node, and **it must never be lowered**: lowering it replaces `talos_machine_secrets` and regenerates the cluster CA and etcd secrets. Leave it alone during the hops; bump it together with the `siderolabs/talos` provider upgrade afterwards.
- **Record the Kubernetes version after every `upgrade-k8s`.** `talosctl upgrade-k8s` patches the live machine configs; Tofu renders whatever `cluster.kubernetes_version` says (currently `1.33.0`). If the two disagree, the next `talos-cluster` apply pushes the old component images back. Do not apply `talos-cluster` between hops except to record a new version.
- **Every node drain is a short outage.** 75 Deployments/StatefulSets run a single replica, 24 Ceph RBD volumes must detach and re-attach, and no PodDisruptionBudget exists. Expect 1 to 5 minutes of downtime per app on the node being drained; control planes also run workloads (`allowSchedulingOnControlPlanes`), so plan the window accordingly and do not start with other changes in flight.
- **NetworkPolicies are not enforced** (plain Flannel, no policy engine). Do not turn on Talos' opt-in `kubeNetworkPoliciesEnabled`, and do not start the [enforcement rollout](./enable-network-policy-enforcement.md), while a node upgrade is in flight: it would suddenly enforce every policy in the cluster and has its own plan.
- **Backups first.** Do not start until backups are proven: a fresh `velero backup` `Completed` and a scratch-namespace restore (see [Restore From a Backup](./restore-from-a-backup.md)). `kubectl get backupstoragelocation -n velero` must show `Available`; the default location is Garage (a single-replica StatefulSet that will itself be rescheduled by drains).
- **Talos API access from Kubernetes (for tuppr, #156).** The control-plane machine config carries `machine.features.kubernetesTalosAPIAccess` with role `os:admin` and namespace `tuppr` (`control-plane.yaml.tftpl`). Talos rejects the feature on workers (`can only be enabled on control plane machines`); the certificate a control plane mints is signed by the Talos CA every node trusts, so workers need nothing (checked on all three workers with the credential tuppr mounts). Applying it changes no running service: `talosctl apply-config --dry-run` reports "Applied configuration without a reboot" on all three control planes (re-check that after a Talos minor). Anything that can create a `talos.dev` `ServiceAccount` in the `tuppr` namespace can manage every node, so nothing else may run there.
- Run `terragrunt` only from your own shell; every `talosctl`/`kubectl` command below is the operator's.

## Routine upgrades (tuppr)

A Talos or Kubernetes bump is a PR that changes `spec.talos.version` (`TalosUpgrade/cluster`) or `spec.kubernetes.version` (`KubernetesUpgrade/kubernetes`) in `apps/tuppr/overlays/prod/upgrades.yaml`. Merging it is the go-ahead: tuppr waits for the Saturday 10:00 America/New_York window and then rolls the nodes, with the health checks and alert silences described on its [explanation page](../explanation/tuppr.md). Before merging:

1. Everything in "Read this first" below that is not about `talosctl` still applies: a fresh Velero backup `Completed`, `backupstoragelocation` `Available`, the prerequisites for the Kubernetes step, an etcd snapshot for a minor version.
2. One minor at a time, from the latest patch of the current minor. A patch release of the current minor needs only the version field.
3. For a Kubernetes bump, set `cluster.kubernetes_version` in `tofu/live/prod/env.hcl` in the same PR and apply `talos-cluster` only after the roll has finished.
4. Say in the PR when the window is, and whether to expect the cluster to be busy then (every node drain is one to five minutes of downtime for the single-replica apps on it).

After the roll: `kubectl get talosupgrade,kubernetesupgrade`, `talosctl health`, every Argo CD application `Synced`/`Healthy`, and delete a Failed `*-kopia-maintain-job` once the next one for that repository is `Complete` (see "What hops B to E taught us").

## The path

| Hop | Talos | Then Kubernetes (`upgrade-k8s`) | What changes for this cluster |
|---|---|---|---|
| A | 1.10.0 -> **1.10.9** | stay on 1.33.0 (optional 1.33.13) | **Done 2026-12-18** on all six nodes (see "What hop A taught us" below). Also introduced the factory installer. |
| B | 1.10.9 -> **1.11.6** | 1.33 -> **1.34.13** | **Done 2026-12-18.** etcd 3.5 -> 3.6 (an etcd downgrade API exists from here); image references must carry a tag. |
| C | 1.11.6 -> **1.12.12** | 1.34 -> **1.35.12** | **Done 2026-12-18.** stricter default sysctls (check `talosctl get kernelparamstatus`), tighter API-server ciphers, persistent logs in `/var/log`. |
| D | 1.12.12 -> **1.13.13** | 1.35 -> **1.36.8** | **Done 2026-12-18.** manifests applied server-side with pruning; client-side drain in `upgrade`; TLS 1.3 minimum for the Talos API. |
| E | 1.13.13 -> **1.14.8** | 1.36 stays; **1.37.4** waits for the add-ons (see prerequisites) | **Talos done 2026-12-18.** `ghcr.io/siderolabs/installer` is no longer published (use the Image Factory); etcd 3.7; etcd metrics/health move to port **2383**; kube-proxy configured from a file; Flannel uses nftables; NTS time sync. |

Totals: 5 hops x 6 nodes = 30 reboots. Each hop is complete only when all six nodes are on it and healthy. Soaking a hop overnight before the next is the careful option; on 2026-12-18 hops B to E ran back to back in about two hours with the checks below after every node and every `upgrade-k8s`, and nothing needed a rollback. Talos 1.14 leaves community support when 1.15.0 ships (the docs say 2026-12-23), so expect one more hop in January; nothing here prepares for 1.15 beyond getting to 1.14.

Do not skip minors. Do not take Kubernetes 1.38 (not supported by Talos 1.14, one day old at writing).

### Prerequisites per Kubernetes step

| Kubernetes | Needs first |
|---|---|
| 1.34 | cert-manager >= 1.20 (1.15 is already outside its tested range on 1.33) |
| 1.35 | nothing further; the last version ingress-nginx 1.15 was tested on |
| 1.36 | Argo CD 3.x applied (3.6 supports 1.34-1.37); cert-manager 1.21.x supports up to 1.36; accept that ingress-nginx will never be tested above 1.35 (it uses only stable APIs) |
| 1.37 | cert-manager 1.22 (1.21 stops at 1.36), applied through `core-addons`; and a ceph-csi RBD driver that supports 1.37. **Currently blocked:** ceph-csi 3.18.2 supports Kubernetes 1.34-1.36, and 3.19 removes the Helm chart, so reaching 1.37 means moving to the Ceph-CSI operator first |

Apply the add-on PRs (`core-addons` stages) before the Kubernetes steps that need them, and stop at 1.35 if any of them is not in yet. Also bump the `kubectl` pin in `mise.toml` as Kubernetes advances (kubectl must stay within one minor of the API server; the pin is 1.36.8).

## One-time setup

1. **talosconfig.** `~/.talos/config` may only hold a stale context from the retired dev cluster. Create one for prod: `cd tofu/live/prod/talos-cluster && terragrunt output -raw talosctl_config > ~/.talos/prod.yaml && chmod 600 ~/.talos/prod.yaml && export TALOSCONFIG=~/.talos/prod.yaml`. It holds the admin client key: never commit or paste it.
2. **talosctl binaries.** Keep one per hop (`curl -fL https://github.com/siderolabs/talos/releases/download/v1.11.6/talosctl-linux-amd64 -o ~/bin/talosctl-1.11.6 && chmod +x ~/bin/talosctl-1.11.6`). The installed client is v1.12.0. Use the binary that matches the version the cluster is running when you run `talosctl upgrade`, and the one matching the new version for `upgrade-k8s`; `talosctl version` prints both sides, and a skew complaint means switch binary.
3. **Node variables** (used below):
   ```bash
   export CP1=192.168.160.3 CP2=192.168.160.4 CP3=192.168.160.5   # k8s-ctrl-00/01/02
   export W1=192.168.160.6 W2=192.168.160.7 W3=192.168.160.8      # k8s-node-00/01/02
   ```
4. **Installer image (decided 2026-12-18).** The nodes now run the **qemu-guest-agent-only** schematic `ce4c980550dd2ab1b17bbf2b08801c7eb59418eafe8f279833297925d67c7515` (registered with `POST https://factory.talos.dev/schematics`; its `nocloud-installer` image exists for v1.10.9 and v1.11.6, re-check for later hops). The Tofu schematic (`3d045caf…`, `nut-client` + `qemu-guest-agent`) is stale: `nut-client` was dropped because it needs an `ExtensionServiceConfig`, and the Tofu change to match (ISO replacement, `install.image`) is still to do. Extension services that are not up block Talos' boot sequence (see below), so never add an extension without its prerequisite. Either way the installer must come from the Image Factory, not `ghcr.io/siderolabs/installer` (not published from 1.14). Checked 2026-12-17: `factory.talos.dev/nocloud-installer/<schematic-id>:<version>` resolves for v1.10.9, v1.11.6, v1.12.12, v1.13.13 and v1.14.8 with both schematics (`metal-installer`, the form the 1.14 docs show, resolves too), so one form works for every hop. Re-check before each hop, because the factory builds on demand and the first request can take minutes: `docker buildx imagetools inspect factory.talos.dev/nocloud-installer/<id>:v1.11.6`. After the first hop `talosctl -n $CP1 get extensions` shows the schematic.

## Per hop

### 1. Pre-flight

```bash
talosctl -n $CP1 health --control-plane-nodes $CP1,$CP2,$CP3 --worker-nodes $W1,$W2,$W3
talosctl -n $CP1,$CP2,$CP3 etcd status
talosctl -n $CP1 etcd members
talosctl -n $CP1 etcd snapshot ~/etcd-prod-$(date +%F)-pre-hop-X.db      # copy it off this machine
talosctl -n $CP1,$CP2,$CP3,$W1,$W2,$W3 version
talosctl -n $CP1 get machineconfig -o yaml > ~/mc-pre-hop-X.yaml          # holds secrets: keep it private, never commit
for n in k8s-ctrl-00 k8s-ctrl-01 k8s-ctrl-02 k8s-node-00 k8s-node-01 k8s-node-02; do   # there is no `talosctl df` in 1.10
  kubectl get --raw /api/v1/nodes/$n/proxy/stats/summary | jq -r '"'$n' avail GiB: \(.node.fs.availableBytes/1073741824)"'
done   # every node that may receive a drained node's pods needs about 12 GiB free; each new minor adds images
kubectl get nodes -o wide
kubectl get pods -A | grep -vE 'Running|Completed'                         # note anything already broken
kubectl get backupstoragelocation -n velero
velero backup get | head -5                                                # newest daily backup Completed within 24h
```

Pre-existing noise to expect until their own fixes land: `gluetun-qbittorrent` (Init crash loop) and `bazarr` (CrashLoopBackOff). The arr stack is currently scaled to 0, so neither shows.

### 2. Upgrade the nodes, one at a time

Order: workers `k8s-node-02` ($W3), `k8s-node-01` ($W2), `k8s-node-00` ($W1); then control planes `k8s-ctrl-02` ($CP3), `k8s-ctrl-01` ($CP2), and `k8s-ctrl-00` ($CP1) last, switching the `-n`/endpoint used for API calls to another control plane while it upgrades (it also hosts Argo CD and the ingress controller). Never two nodes at once; Talos refuses an upgrade that would lose etcd quorum. Wait for the node to be `Ready`, `talosctl health` clean and all pods Running before the next.

```bash
IMG=factory.talos.dev/nocloud-installer/<schematic-id>:v1.11.6      # the hop's version
talosctl -n $W3 upgrade --image "$IMG" --wait --timeout 20m          # second terminal: talosctl -n $W3 dmesg -f
talosctl -n $W3 version                                              # Tag = the new version
kubectl get node k8s-node-02 -o wide                                 # Ready, new osImage
```

Always pass `--image` (the client's default is the stale ghcr installer). Talos cordons and drains the node, writes the image to the inactive A/B slot and reboots via kexec; budget 2 to 5 minutes per node. Do not use `--force` (it skips the etcd health checks). Use `--stage` only if a normal upgrade fails because filesystems cannot be unmounted. `--reboot-mode powercycle` bypasses kexec if a node hangs.

### 3. Upgrade Kubernetes

Only after all six nodes are on the hop's Talos version:

```bash
talosctl -n $CP1 upgrade-k8s --to 1.34.13 --dry-run     # read the deprecation summary
talosctl -n $CP1 upgrade-k8s --to 1.34.13 --with-docs=false --with-examples=false
kubectl get nodes -o wide; kubectl get pods -n kube-system
```

It patches each control plane's component images, the kube-proxy DaemonSet and every kubelet, then re-applies the Flannel/CoreDNS manifests; it is safe to re-run after a failure. Kubelet restarts may restart workloads. Watch `talosctl -n $CP1 logs kube-apiserver` after the first control-plane component changes: the applied config still uses the `v1alpha1` PodSecurity admission configuration, and if a Kubernetes minor stopped decoding it the API server would crash-loop (unverified for 1.34-1.37; the staged control-plane-first upgrade surfaces it with one node down).

### 4. Record and verify

1. Set `cluster.kubernetes_version` in `tofu/live/prod/env.hcl` to the version just installed (PR, merge, then `terragrunt plan` in `talos-cluster`: expect no change to `proxmox_virtual_environment_vm.nodes`; any VM change line means stop).
2. `talosctl health`, `etcd status`, `kubectl get pods -A`, `kubectl get applications -n argocd` (all Synced/Healthy at the current revision), the pod/application snapshot you took before the first hop, and a login to Argo CD, Grafana and one public app.
3. After the first Kubernetes step: `kubectl get --raw /metrics | grep apiserver_requested_deprecated_apis` (today only core `Endpoints` v1 shows up, which is not removed).
4. After hop B, confirm etcd 3.6.x on all three control planes (`talosctl -n $CP1,$CP2,$CP3 etcd status`). After hop E confirm etcd 3.7.x and that Prometheus still scrapes etcd (port 2383 vs 2381).

## What hop A taught us (2026-12-18)

Hop A took all six nodes from 1.10.0 to 1.10.9 with the `ce4c9805…` schematic. When nothing blocks, a drain plus upgrade plus reboot is 1 to 2 minutes per node. Things that cost time, so you do not repeat them:

- **An extension service that is not up holds the whole boot.** Talos' `startAllServices` waits for every extension service to be up. `ext-qemu-guest-agent` waits for `/dev/virtio-ports/org.qemu.guest_agent.0` and `ext-nut-client` waits for an `ExtensionServiceConfig`; either one leaves the node at machine stage `booting` while Kubernetes looks fine. Symptoms: `talosctl upgrade --wait` hangs to its timeout, `talosctl health` fails with "nodes are not running: booting", and the `talos-cluster` plan fails on its `talos_cluster_health` data source. Check `talosctl get machinestatus` (stage must be `running`) after every node.
- **The guest-agent device needs the VM restarted by Proxmox, not Talos.** It is added when QEMU starts, so a kexec reboot never adds it. It is now in Tofu (`agent` block). Order per node: drain, targeted `terragrunt apply` of that VM (the provider stops and starts it), wait for the node to be Ready, then `talosctl upgrade` to the extension image, then uncordon. Never a plain `terragrunt apply`: it restarts all VMs at once.
- **Root disks were too small.** Draining the busiest node onto one with about 6 GiB free hit kubelet `EvictionThresholdMet`, a `DiskPressure` taint and `ImagePullBackOff` ("failed to prepare extraction snapshot"); Keycloak and the databases were down about 8 minutes. Recovery was to uncordon the drained node and delete the stuck pods so they went back to a node with their images cached. The disks are now 40 GB (`node_resources.<role>.disk_gb`). A disk grow is online, but on Talos 1.10 `/var` only grows into it at the next reboot (an upgrade reboot counts).
- **Leftover `Failed` pods after a node shutdown.** The kubelet marks pods "terminated in response to imminent node shutdown" and the controllers replace them, but the dead copies stay. Delete them: `kubectl delete pods -A --field-selector=status.phase=Failed`.
- **A pod that was stuck on a dead dependency stays stuck.** An `oauth2-proxy` that started while Keycloak was down exited and sat in backoff; deleting the pod restarted it at once.
- Garage was liveness-killed after each move to another node (the same I/O hang seen during backups); it recovers on its own.
- Mixed patch versions inside one minor are fine while a hop is in progress.

## What hops B to E taught us (2026-12-18)

With the guest agent in place and the disks grown, each node took 1 to 3 minutes: `kubectl drain`, `talosctl upgrade --image <factory installer> --wait` with the client that matches the version the node is running, wait for machine stage `running` and Ready, then check pods and Argo CD. A control plane takes about 2 minutes; a whole hop (six nodes) took 15 to 25 minutes. The same checks ran after every node and the batch stopped at the first anomaly: `talosctl health`, `etcd status` for control planes, no pod that is not Ready, all 20 Argo CD applications Synced and Healthy.

- **Take an etcd snapshot before each hop and again before its control planes.** Every node also got a machine-config dump (it holds secrets: keep it out of git).
- **After a node moves, Argo CD can show applications as `Unknown`.** The repo-server restarts on the drained node and the application controller records `connection refused` until its next refresh; `kubectl -n argocd annotate application <app> argocd.argoproj.io/refresh=hard` clears it. A velero `*-kopia-maintain-job` pod in `Error` right after a drain ran while Garage was moving; Velero starts a new job within a minute, but the failed Job object stays and raises a `KubeJobFailed` alert in Discord. Once a newer job for the same repository is `Complete`, delete the failed one (`kubectl -n velero delete job <name>`).
- **Talos 1.13 and later uncordon the node themselves after `upgrade`**, so a manual `kubectl uncordon` reports "already uncordoned".
- **`upgrade-k8s` is worth running once more after the last Talos hop.** Talos 1.14's bootstrap manifests differ from 1.13's (Flannel 0.28.8 to 0.28.11 with `EnableNFTables`, kube-proxy and CoreDNS resources and affinity). `talosctl upgrade-k8s --to <current version>` with the 1.14 client applied them in under two minutes with no pod restarts beyond the Flannel DaemonSet roll. Always run `--dry-run` first and read the manifest diff.
- **Flannel and CoreDNS move on every Kubernetes step** (Flannel 0.26.7 to 0.27.4 to 0.28.9 to 0.28.8, CoreDNS 1.12.1 to 1.14.7). Pods keep their existing connectivity through the DaemonSet roll; check an external URL through ingress before and after.
- **Hop C changes sysctls** (`fs.protected_fifos`/`protected_regular` 2, `kernel.yama.ptrace_scope` 2, `kptr_restrict` 2, `unprivileged_userfaultfd` 0, among others). Nothing in this cluster depended on the old values.
- **etcd** was 3.6.5 after hop B and 3.7.4 after hop E; the cluster version only moves up when the last member has upgraded. Prometheus has no etcd scrape target here, so the port 2383 change affects nothing.
- **NTS time sync works** (the nodes use the default `time.cloudflare.com`); `talosctl logs controller-runtime` shows `NTS response` lines with a few ms offset.
- **The Prometheus image has no `wget`.** Query it through the API server: `kubectl get --raw /api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/alerts`.
- **Recording the version in Tofu is a no-op on the nodes.** With `cluster.kubernetes_version` set to the live version, `talos-cluster` plans six in-place `talos_machine_configuration_apply` updates and nothing for the VMs. Saving the plan (`-out`) and diffing each rendered `machine_configuration` against `talosctl get machineconfig` showed zero differences on all six nodes, so the apply only updated Tofu's state and the next plan reported no changes. Do that comparison before the first apply; delete the plan file afterwards because it holds the machine secrets.
- **The machine configs still say `install.image: ghcr.io/siderolabs/installer:v1.10.0`.** `talosctl upgrade --image` does not change that field. The image still exists, but it matters for a reset or reinstall; reconcile it in the post-hop Tofu change below.

## Rollback

- A failed boot reverts to the previous A/B image by itself. Manually: `talosctl -n <ip> rollback` (reboots into the previous image).
- After hop B, etcd's storage is 3.6. Rolling the OS back to 1.10 once all control planes are upgraded needs the etcd downgrade procedure (see the Talos "etcd maintenance" page for your version before you need it); roll a single node back before the cluster version moves. Hop E moves etcd to 3.7.1; read its downgrade notes before starting E.
- Kubernetes minor downgrades are not supported. The last resort is an etcd snapshot restore (`talosctl bootstrap --recover-from=<snapshot>` on a wiped control plane) plus Velero for workloads. Keep the per-hop snapshot and machine-config dumps until the next hop is stable.

## After the last hop

1. Reconcile Tofu in separate, plan-reviewed PRs: template `install.image` into the control-plane and worker machine-config patches (matching the schematic you chose), bump `talos_version` and the `siderolabs/talos` provider together (0.8.1 embeds Talos 1.10; 0.12.0 embeds 1.14 and changes the generated config for every node, so the plan will be large), and update the `kubectl` pin.
2. Check disk usage on the nodes (each hop leaves old images behind) and Prometheus targets.
3. Update this page's "path" table for the next Talos minor.
