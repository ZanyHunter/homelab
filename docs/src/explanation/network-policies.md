# NetworkPolicies and Pod Security Admission

Every namespace this repo manages is default-deny on both ingress and egress, with explicit allow rules for only the traffic that's actually needed — and carries an explicit, justified Pod Security Admission (PSA) level instead of the cluster's implicit unrestricted default. Namespaces owned by a Tofu unit get `kubernetes_network_policy`/namespace-label resources in that unit (`core-addons`, `backup`, `keycloak-infra`, `keycloak-realm`, `observability`); the apps under `apps/` carry `network-policies.yaml` in their `base/`. Every cross-namespace rule below references another namespace purely by its automatic `kubernetes.io/metadata.name` label, not a Terragrunt output.

> **Status: the policies are not enforced yet.** The CNI is plain Flannel, which has no policy engine, so every NetworkPolicy in the cluster is accepted by the API and ignored by the dataplane. Found by opening a TCP connection from a pod in `homepage` to the `vaultwarden` Service despite default-deny policies in both namespaces. The earlier "verified against real functionality" claims in this page's history only proved the apps worked, not that anything was blocked. [Enable NetworkPolicy Enforcement](../guides/enable-network-policy-enforcement.md) is the rollout; the policy set was audited and corrected beforehand because a set that has never been enforced always has gaps (see [What the audit found](#what-the-audit-found)).

---

## The engine: kube-network-policies, deployed by this repo

Recommended and staged in `apps/kube-system/`: [kubernetes-sigs/kube-network-policies](https://github.com/kubernetes-sigs/kube-network-policies) **v1.2.0** as a DaemonSet next to Flannel, managed by ArgoCD. Flannel keeps doing the networking; the agent adds an nftables/NFQUEUE hook that judges the first packet of every new connection of pods selected by some policy (`pkg/dataplane/controller.go`: "network policies are applied ONLY at the time the connection is initiated"). Flannel's own docs name it as the supported way to add policy ([flannel `netpol.md`](https://github.com/flannel-io/flannel/blob/master/Documentation/netpol.md)).

| Option | Node reboots | Talos / Tofu change | Verdict |
|---|---|---|---|
| **kube-network-policies v1.2.0 via GitOps (chosen)** | none | none | Adds one DaemonSet. Fail-open by default (`--fail-open=true`): if the agent stops, the nfqueue rule bypasses and traffic flows. Rollback is deleting the DaemonSet. Can be switched on node by node. Newest fixes. |
| Talos' `kubeNetworkPoliciesEnabled` ([docs](https://docs.siderolabs.com/kubernetes-guides/cni/flannel)) | none, but needs the bootstrap manifests re-synced (`upgrade-k8s`) and a machine-config change through Tofu | `KubeFlannelCNIConfig` document or legacy `cluster.network.cni.flannel`; `talos_version` in `env.hcl` is still `v1.12.0`, so the patch has to be written for a config version that predates the option | Same engine, older: Talos 1.14.8 hard-codes `KubeNetworkPoliciesVersion = "v1.1.2"` ([constants.go](https://github.com/siderolabs/talos/blob/v1.14.8/pkg/machinery/constants/constants.go)) and mounts no NRI socket ([siderolabs/talos#15189](https://github.com/siderolabs/talos/issues/15189)), so new pods have an unenforced window. v1.1.3 fixed replies of connections that predate the agent being dropped ([#418](https://github.com/kubernetes-sigs/kube-network-policies/issues/418)) and node-initiated probe packets ([#417](https://github.com/kubernetes-sigs/kube-network-policies/issues/417)); v1.2.0 closed the pod-start window ([#452](https://github.com/kubernetes-sigs/kube-network-policies/issues/452)). Talos `main` is on v1.1.3. Revisit once a Talos release ships v1.2.0 or later. |
| Replace Flannel with Cilium | every pod on every node restarts; a six-node Talos cut-over took a planned window ([field report](https://stdout.adegoodyer.com/posts/flannel-to-cilium-in-an-hour)) | `cluster.network.cni.name: none` (and optionally `proxy.disabled`), Helm install ([Sidero guide](https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium), [Cilium on Talos](https://docs.cilium.io/en/stable/installation/k8s-install-talos-linux)) | Best long-term feature set (audit mode, Hubble), but it rebuilds the dataplane under a live production cluster with MetalLB L2, Ceph RBD stalls and single-replica databases, and has no instant rollback. Disproportionate for enforcing 194 L3/L4 policies. |
| Cilium chaining on Flannel ([blog walk-through](https://blog.zwindler.fr/en/2026/03/15/flannel-and-networkpolicies-how-to-add-support-with-cilium-in-cni-chaining-mode)) | pods restart to pick up the chained CNI config | CNI config surgery on Talos' managed Flannel | Unsupported shape on Talos, two moving datapaths. Rejected. |

**Why not Talos' built-in switch.** It is the same agent, minus fixes this cluster needs, behind a machine-config change that touches all control planes and needs a manifest re-sync. Deploying the agent ourselves gives a pinned digest, GitOps rollback and a per-node canary. When Talos ships a recent enough agent, switching is one `KubeFlannelCNIConfig` field plus deleting `apps/kube-system/`.

**Why the agent lives in `kube-system`.** The ApplicationSet derives each app's namespace from its directory name, and `kube-system` already runs the privileged `kube-flannel` and `kube-proxy` DaemonSets. A dedicated namespace would have been a fifth `privileged` one for a single DaemonSet.

**Why `apps/kube-system/` has no `overlays/prod`.** The ApplicationSet only discovers `apps/*/overlays/prod`, and merging that overlay is what turns enforcement on for all 36 namespaces. The staged directory is inert until the user adds it in a separate PR (see the guide).

### What enforcement looks like to a policy author

These are consequences of how the agent hooks packets, and they decide what a correct policy is. The first three are why the audit found real gaps.

- **Rules are judged after kube-proxy's DNAT.** Ports are the pod's container ports and destinations are pod or node IPs, never Service ClusterIPs/ports. `allow-webhook-ingress` on `443` never matched a webhook listening on `10250`; `10.96.0.1/32:443` never matched the API server, which is `192.168.160.3-5:6443` (this is also why [cert-manager's own best-practice values added port 6443](https://github.com/cert-manager/cert-manager/pull/9753)). Keep the ClusterIP rule next to the real one only for engines that evaluate before DNAT.
- **`ipBlock` matches pod IPs.** `0.0.0.0/0:443` also reaches port 443 of every pod. Internet-egress rules in this repo `except` the pod CIDR (`10.244.0.0/16`) and anything that must reach an in-cluster HTTPS backend (Keycloak through ingress-nginx) has its own `namespaceSelector` rule.
- **`hostNetwork` pods are outside policy**, and their endpoints are node IPs. Prometheus scraping node-exporter and the kubelet, and anything calling the API server, needs an `ipBlock` rule over the node subnet. v1.2.0 skips `hostNetwork` pods when selecting; v1.1.x enrolled the node IP of every namespace-wide default-deny's `hostNetwork` pods ([#380](https://github.com/kubernetes-sigs/kube-network-policies/issues/380)), which is one more reason not to run an old agent here.
- **Node-originated root traffic is accepted** (`meta skuid 0`): kubelet probes, `kubectl port-forward`/`exec` need no rule. The API server runs as uid 65534 and is judged, so admission webhooks need the node-subnet ingress rule.
- **Existing connections are not judged at first.** The agent runs `--strict-mode` (default), which re-evaluates established connections at most once an hour, so a wrong policy can surface up to an hour after the agent starts. The guide's canary soak is sized to that.
- **Denials are logged** at default verbosity as `Packet verdict ... verdict="deny" src=... dst=... srcPod=ns/pod dstPod=ns/pod direction=...`; `external` means an IP that is not a pod.
- **Fail-open.** With the default `--fail-open=true` a stopped agent leaves its nftables rules in place but the queue rule has the `bypass` flag, so traffic passes. Stale rules disappear on reboot or when an agent starts again.

## What the audit found

The full per-namespace table (required flow, covering policy, gap) is the [NetworkPolicy Audit](../reference/network-policy-audit.md). The corrections it made, all inert until enforcement and safe to apply first:

| Area | Problem | Fix |
|---|---|---|
| API server egress (argocd, cert-manager, external-secrets, metallb, monitoring, tuppr, velero, ceph-csi, csi-nfs) | ClusterIP `10.96.0.1:443` rule only | add node subnet `:6443` |
| ingress-nginx | no API server egress, no admission-webhook ingress | both added (8443 for the webhook) |
| Webhook ingress (cert-manager, external-secrets, metallb) | Service port 443 instead of container ports 10250/10250/9443 | per-namespace port map |
| monitoring | no rule for API server, node-exporter `:9100`, CoreDNS `:9153`, operator webhook | added |
| cloudflared | edge connection is `7844/TCP`, rule allowed `443` only | `allow-edge-egress` |
| cert-manager | DNS-01 self check queries authoritative nameservers on 53 | `allow-dns01-self-check-egress` |
| ceph-csi-rbd | provisioner needs OSD/mgr ports as well as the monitors | `allow-ceph-osd-egress` |
| arr-stack / media-requests | Seerr to Sonarr/Radarr had an egress rule but no ingress rule; Seerr had no route to TMDB | added both |
| matrix-livekit | lk-jwt-service validates tokens against the homeserver's public hostname | egress to ingress-nginx |
| every `0.0.0.0/0` internet rule | also matched every pod | pod CIDR excepted |

Features that stop working by design once enforced (documented intent, deliberately left closed): changedetection.io and Mealie URL fetching, Jellyfin online metadata, Immich version checks and first-time model downloads, Vaultwarden icons/HIBP/push, Synapse push-gateway calls, Actual bank sync. Decide per app before enforcing; opening one is a pod-scoped `443` rule like Pinchflat's.

---

## The base pattern

Every namespace gets three policies layered together (NetworkPolicies are additive — multiple policies selecting the same pods union their rules, they don't override each other):

1. **`default-deny-all`** — empty pod selector, both `Ingress`/`Egress` policy types, no rules. Everything else is an *additional* allow on top of this.
2. **`allow-dns-egress`** — every pod needs to resolve DNS; egress to `kube-system` on `53/UDP`+`53/TCP`.
3. **`allow-same-namespace`** — ingress+egress between pods in the same namespace. Applied to *every* namespace by default, not judged case-by-case per pod — found live on the very first namespace tackled (`minio`) that even a namespace that looks single-pod can have a same-namespace helper (MinIO's own post-install "make bucket" Job talking to the MinIO Service) that's easy to miss ahead of time. Without this rule, that kind of gap doesn't fail loudly; it just hangs.

Specific cross-namespace traffic gets its own additional policy, e.g. `velero`'s egress to `minio:9000` matched by an ingress rule on the `minio` side, or `ingress-nginx`'s ingress from anywhere on `80`/`443` since it's the cluster's actual entry point, not just another backend.

## Two rules worth knowing about

- **Anything that calls the apiserver directly** (ArgoCD's application-controller, cert-manager, Velero, ingress-nginx, kube-state-metrics, MetalLB's controller, Prometheus itself, tuppr) needs egress to the control-plane node subnet on `6443` — what the `kubernetes.default.svc` ClusterIP (`10.96.0.1:443`) is DNAT'ed to before a policy engine sees the packet. Not a pod, hence an `ipBlock` instead of a namespace/pod selector. The ClusterIP rule stays beside it for engines that evaluate before DNAT.
- **Admission/conversion webhooks** (`cert-manager-webhook`, `metallb-webhook-service`, `external-secrets-webhook`, ingress-nginx's admission webhook, the Prometheus operator, tuppr) need ingress on the webhook's **container** port from the control-plane node subnet — not from any pod, since the apiserver calls webhooks directly from a control-plane node's real IP, which a `namespaceSelector`/`podSelector` can't express. Scoped via `var.network_cidr` (this environment's `env.hcl` value), threaded into `core-addons`/`observability`/`backup` rather than hardcoded.

## Pod Security Admission: what landed where, and why

| Namespace | Level | Why |
|---|---|---|
| `metallb-system`, `csi-driver-nfs`, `monitoring` | `privileged` | Each runs a DaemonSet doing real host-level things — `hostNetwork`/`hostPID` (MetalLB's speaker, node-exporter) or real `mount(2)` syscalls and `hostPath` log mounts (csi-driver-nfs's node-plugin, Alloy). `baseline` already forbids all of these outright; there's no tightening available while these components exist. |
| `argocd`, `cert-manager`, `ingress-nginx`, `keycloak`, `sso-demo` | `restricted` | Every chart involved already ships a `restricted`-compliant `securityContext` by default, or came within one or two explicit fields of it. |
| `minio`, `velero` | `baseline` | The main workload in both passes `restricted` cleanly with an explicit `containerSecurityContext` — but a one-shot Helm hook Job in each (MinIO's `makeBucketJob`/`makeUserJob`, Velero's pre-upgrade `velero-upgrade-crds`) either doesn't expose enough of a `securityContext` value to satisfy `restricted`, or hits a kubelet-level check requiring an explicit `runAsUser` the hook's own chart values don't support setting. PSA applies namespace-wide, so the whole namespace stays at `baseline` rather than patching around a values schema gap for a Job that only runs once per install/upgrade. |

Getting a workload to `restricted` in this repo means: `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `runAsNonRoot: true`, a `runAsUser`, and a `seccompProfile.type: RuntimeDefault` — either via the chart's own `securityContext`/`containerSecurityContext` values, or (for this repo's own hand-rolled resources, like Postgres and `whoami`) set directly.

## Gotchas found live

- **Postgres's existing data directory was owned by uid 70** (`postgres:alpine`'s real user), not the Debian-image uid 999 convention assumed at first — a guessed `runAsUser` produced a real `initdb: could not access directory: Permission denied` against the *existing* database (the real Keycloak realm/user data, not a fresh volume). Confirmed the actual owning uid live via a throwaway non-root debug pod mounted against the same PVC before picking the right value, rather than guessing twice.
- **A StatefulSet doesn't always replace a crash-looping pod under its new spec promptly.** After correcting Postgres's `runAsUser`, the StatefulSet's own spec updated immediately but the *running* pod kept crash-looping under the *old*, wrong spec for several minutes — Terraform's own post-apply rollout wait doesn't proactively nudge this. A manual `kubectl delete pod` forced the controller to recreate it under the corrected spec right away.
- **The `velero-upgrade-crds` hook Job's image has a non-numeric default user** (`cnb`, a Cloud Native Buildpacks convention) — `runAsNonRoot: true` alone isn't enough there; the kubelet can't verify a non-numeric user is actually non-root without an explicit numeric `runAsUser` alongside it.
- **This repo's own custom `install-ksops` initContainer** (on ArgoCD's repo-server, added when GitOps/ksops was wired up) had no `securityContext` at all — the one real gap keeping the `argocd` namespace off `restricted`, easy to miss since it's not part of any upstream chart's own defaults.

## Verifying it's actually enforced

Listing the objects proves nothing: the API accepts a NetworkPolicy whether or not an engine implements it. The only proof is a connection that has to fail:

```bash
kubectl -n homepage run np-probe --rm -i --restart=Never --image=busybox:1.37 \
  --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"np-probe","image":"busybox:1.37","command":["sh","-c","sleep 3; wget -T 3 -qO- http://vaultwarden.vaultwarden.svc.cluster.local/alive; echo exit=$?"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
```

The probe pod inherits `homepage`'s default-deny, so once enforced `exit=1` (timeout) is the correct answer; `exit=0` is the bug this page opens with. The `sleep 3` matters: an older agent does not judge a pod's first second.

```bash
kubectl get networkpolicy -A
kubectl get ns -o custom-columns=NAME:.metadata.name,ENFORCE:.metadata.labels."pod-security\.kubernetes\.io/enforce"
```

Every namespace this repo manages should show at least 3 NetworkPolicies (the base trio) and an explicit `ENFORCE` value — no namespace should show `<none>`. The original Pod Security Admission rollout was verified against real functionality per namespace (a Velero backup against MinIO, a Keycloak login, Grafana/Prometheus/Loki/Alertmanager, an ArgoCD forced resync); the NetworkPolicy half of that round could not have been proven that way, since nothing was blocked.
