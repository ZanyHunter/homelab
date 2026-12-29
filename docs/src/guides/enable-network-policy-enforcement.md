# Enable NetworkPolicy Enforcement

The cluster's 190-odd NetworkPolicies are accepted and ignored today: Flannel has no policy engine. This guide turns enforcement on with [kube-network-policies](https://github.com/kubernetes-sigs/kube-network-policies) (why that engine, and how it sees traffic: [NetworkPolicies and Pod Security Admission](../explanation/network-policies.md)), one node at a time, with a check per namespace and a rollback at every step.

**You run all of this; nothing here is applied by a PR merge until Phase 3.** Prod is the only cluster and has no pre-prod to rehearse on, so the order is: make the policies correct while they are inert, prove the engine on one worker, widen node by node, and only then hand it to ArgoCD.

Enforcement is per pod: a pod is judged exactly when its node runs the agent, for its own egress and for traffic arriving at it. A half-rolled-out cluster is therefore consistent, just partially enforced.

## Phase 0: make the policies correct (inert, safe to do first)

1. **Merge the policy-fix PR.** Its `apps/` changes sync through ArgoCD; with no engine they change nothing observable. Check `kubectl -n argocd get applications` is all `Synced`/`Healthy` afterwards.
2. **Apply the three Tofu units yourself** (`core-addons`, `observability`, `backup`; prod is denied to Claude). The plan must contain only `kubernetes_network_policy` changes. Expect, per unit:
   - `core-addons`: updates in place to `allow_apiserver_egress` (6 namespaces) and `allow_webhook_ingress` (3) and `allow_internet_egress` (3); creates for `allow_apiserver_egress["ingress_nginx"]`, `allow_webhook_ingress["ingress_nginx"]`, `cert_manager_allow_dns01_self_check_egress`, `argocd_allow_ingress_nginx_egress`, `ceph_csi_rbd_allow_osd_egress`, `cloudflared_allow_edge_egress[0]`. `ingress_nginx_allow_backend_egress` shows no diff (the new `pod_cidr` default equals the old literal).
   - `observability`: updates to `allow_apiserver_egress`, `allow_scrape_targets_egress`, `allow_internet_egress`; creates for `allow_webhook_ingress`, `allow_node_exporter_egress`, `allow_ingress_nginx_egress`.
   - `backup`: update to `velero_allow_apiserver_egress`. The unit has a new required input `network_cidr`, already wired in `tofu/live/prod/backup/terragrunt.hcl`.
   Anything else in a plan (a Helm release, a Deployment) means stop and ask.
3. **Confirm the Ceph public network.** `allow-ceph-osd-egress` defaults to the /24 of the first monitor (`192.168.150.0/24`). On a Proxmox node: `ceph config get mon public_network`. If it differs, set `ceph.public_network` in `tofu/live/prod/env.hcl` and re-apply `core-addons`.
4. **Decide the features that stop working by design** (list in the explanation page: changedetection.io and Mealie fetching URLs, Jellyfin metadata, Immich model downloads, Vaultwarden icons, Synapse push, Actual bank sync). Opening one is a pod-scoped `443` rule in that app's `network-policies.yaml`; do it before enforcement, not after.
5. **Preconditions**: no tuppr run in flight (`kubectl get talosupgrade,kubernetesupgrade` both `Completed`); a fresh `velero backup` `Completed` (see [Restore From a Backup](./restore-from-a-backup.md)); Prometheus targets all up.
6. **Snapshot the healthy state** so Phase 1+ has something to diff against:

```bash
mkdir -p ~/netpol-rollout && cd ~/netpol-rollout
kubectl get pods -A --no-headers | grep -v -E 'Running|Completed' | sort > pods-before.txt
kubectl -n argocd get applications --no-headers | sort > argo-before.txt
kubectl get certificate -A --no-headers | sort > certs-before.txt
kubectl get --raw '/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/targets?state=active' \
  | jq -r '.data.activeTargets[] | [.scrapePool, .health, .scrapeUrl] | @tsv' | sort > targets-before.tsv
awk -F'\t' '$2!="up"' targets-before.tsv   # should print nothing
```

7. **Define the probe helper.** It starts a throwaway pod *inside a given namespace* (so it inherits that namespace's policies), optionally pinned to a node, waits three seconds, then runs your command. It is the quickest honest answer to "is this flow allowed?":

```bash
np_probe() { local ns=$1 node=$2 cmd=$3 name spec; name=np-probe-$RANDOM
  spec=$(jq -cn --arg n "$name" --arg c "sleep 3; $cmd" --arg node "$node" '{spec:({securityContext:{runAsNonRoot:true,runAsUser:65534,seccompProfile:{type:"RuntimeDefault"}},containers:[{name:$n,image:"busybox:1.37",command:["sh","-c",$c],securityContext:{allowPrivilegeEscalation:false,capabilities:{drop:["ALL"]}}}]} + (if $node!="-" then {nodeName:$node} else {} end))}')
  kubectl -n "$ns" run "$name" --rm -i --restart=Never --image=busybox:1.37 --overrides="$spec"; }
```

Before the engine exists, this proves the problem:

```bash
np_probe homepage - 'wget -T 3 -qO- http://vaultwarden.vaultwarden.svc.cluster.local/alive; echo exit=$?'
```

`exit=0` today. After enforcement the same line must print `exit=1`.

## Phase 1: one worker (canary)

`apps/kube-system/overlays/canary` runs the agent only on the nodes listed in its `values`, currently `k8s-node-02`. The ApplicationSet does not see it (it only discovers `overlays/prod`), so this is a manual `kubectl apply`; the manifests were accepted by a server-side dry run, nothing else was run against the cluster.

```bash
kubectl apply -k apps/kube-system/overlays/canary
kubectl -n kube-system rollout status ds/kube-network-policies
kubectl -n kube-system get pods -l app=kube-network-policies -o wide
kubectl -n kube-system logs -l app=kube-network-policies --tail=40
```

Healthy: one pod `Running` on `k8s-node-02`, and no `failed to connect to NRI` line (the agent learns pod IPs from containerd through `/var/run/nri/nri.sock`). **If NRI fails or the netns mount is rejected, stop**: delete the DaemonSet, and either fix the host path or add `--disable-nri` to the args and accept the one-second unenforced window of a new pod ([kube-network-policies#452](https://github.com/kubernetes-sigs/kube-network-policies/issues/452)) before going on. This is the one thing in this design that was not checkable from outside the nodes.

**Prove enforcement on that node, with a positive control:**

```bash
np_probe homepage k8s-node-02 '
  echo "DNS (allowed):";            nslookup vaultwarden.vaultwarden.svc.cluster.local | tail -2
  echo "ingress-nginx (allowed):";  wget -T 3 -S -O- http://ingress-nginx-controller.ingress-nginx.svc.cluster.local/ 2>&1 | grep -m1 HTTP/
  echo "vaultwarden (BLOCKED):";    wget -T 3 -qO- http://vaultwarden.vaultwarden.svc.cluster.local/alive; echo exit=$?'
```

Expected: DNS resolves, nginx answers (`HTTP/1.1 404`), the last line times out with `exit=1`. The agent logs the drop:

```bash
kubectl -n kube-system logs -l app=kube-network-policies --since=5m | grep 'verdict="deny"'
```

**Soak for at least an hour.** The agent runs `--strict-mode` and re-judges established connections at most once an hour, so a wrong policy can surface up to an hour late. Meanwhile use the apps that run on that node (`kubectl get pods -A -o wide --field-selector spec.nodeName=k8s-node-02`), and watch denials grouped by flow:

```bash
deny_summary() {
  kubectl -n kube-system logs -l app=kube-network-policies --since="${1:-10m}" --tail=-1 --prefix \
  | grep 'verdict="deny"' \
  | sed -E 's/^\[pod\/([^]\/]+)\/[^]]*\].*src="([^"]+)" dst="([^"]+)" srcPod="([^"]+)" dstPod="([^"]+)" direction="([^"]+)".*/\6 \4 -> \5  (\2 -> \3) on \1/' \
  | sort | uniq -c | sort -rn | head -40
}
deny_summary 60m
```

Every line has to be explained before moving on. `egress` means the *source* pod's egress policies refused it, `ingress` the *destination* pod's; `external` is an IP that is not a pod (a node, the API server, the internet). Note the destination is post-DNAT: a Service port is never what you see, the pod's container port is. Either the flow is wrong and should stay blocked, or the policy needs a rule: fix it in the repo, let it sync, re-check. Only a clean log moves on.

## Phase 2: the rest of the nodes

Add nodes to the overlay's `values` list in this order, re-apply, and run the [namespace checks](#namespace-checks) after each step; wait 15 minutes between nodes and read `deny_summary 15m`:

1. workers `k8s-node-01`, then `k8s-node-00`;
2. control planes `k8s-ctrl-02`, `k8s-ctrl-01`, `k8s-ctrl-00` (they run workloads too; the static control-plane pods are `hostNetwork` and unaffected).

```bash
$EDITOR apps/kube-system/overlays/canary/kustomization.yaml   # add the node under values:
kubectl apply -k apps/kube-system/overlays/canary
```

Do not edit the overlay in git: it is a scratch file for this phase, and the go-live PR does not need it.

## Phase 3: hand it to ArgoCD (the go button)

Once every node is enforcing and a full soak is clean, make the state declarative. In a PR, add `apps/kube-system/overlays/prod/kustomization.yaml`:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../base
```

In the same PR flip the status notes (`CLAUDE.md` NetworkPolicies bullet and the banner in `docs/src/explanation/network-policies.md`) from "not enforced" to "enforced by kube-network-policies". On merge the ApplicationSet creates the `kube-system` Application, which adopts the existing DaemonSet (same name) and removes the node affinity, rolling the agent over every node. There is no gap in enforcement because the old pods keep their nftables rules while they restart (fail-open applies only while no agent runs on a node).

Afterwards: `kubectl -n argocd get application kube-system` is `Synced`/`Healthy`, and re-run the probe from Phase 1 on a node that was not part of the canary.

## Namespace checks

Run after every phase step. "Before" files are from Phase 0.

| Area | Check | Healthy |
|---|---|---|
| everything | `kubectl get pods -A --no-headers \| grep -v -E 'Running\|Completed' \| sort \| diff pods-before.txt -` | no new entries |
| everything | `kubectl -n argocd annotate application --all argocd.argoproj.io/refresh=hard --overwrite`, then `kubectl -n argocd get applications --no-headers \| sort \| diff argo-before.txt -` | no diff after a minute (proves argocd to API server and repo-server to GitHub) |
| ingress-nginx | `curl -sI https://argocd.<domain>/` and every other hostname in [Deployed Apps](../reference/deployed-apps.md); `kubectl -n homepage annotate ingress homepage netpol-check=1 --overwrite --dry-run=server` | 200/302 responses; the dry run is `(server dry run)`, not a webhook timeout |
| cert-manager | create the DNS-01 certificate below and wait for it | `Ready` within a few minutes |
| external-secrets | `kubectl get externalsecret -A --no-headers \| grep -v SecretSynced`; `kubectl -n immich get externalsecret -o name \| head -1 \| xargs kubectl -n immich annotate --overwrite --dry-run=server netpol-check=1` | nothing listed; dry run succeeds |
| metallb-system | `curl -skI https://192.168.160.9/ \| head -1`; `kubectl -n metallb-system annotate ipaddresspool --all netpol-check=1 --overwrite --dry-run=server` | HTTP answer; dry run succeeds |
| monitoring | the targets query from Phase 0 diffed against `targets-before.tsv`; Grafana login through Keycloak; Alertmanager shows no `TargetDown` | no diff, login works |
| velero / garage | `velero backup create netpol-smoke --include-namespaces vaultwarden --wait` (a Ceph volume: node-agent to Garage), then `velero backup describe netpol-smoke` and `velero backup delete netpol-smoke --confirm` | `Completed`, volume `Backup: Completed` |
| ceph-csi-rbd | PVC below | `Bound` |
| cloudflared | `kubectl -n cloudflared logs deploy/cloudflared --tail=20`; open `https://photos.thepugh.family` from outside the LAN | `Registered tunnel connection`, page loads |
| keycloak, argocd, grafana, paperless, immich, any OIDC app | complete one real login | lands in the app |
| arr / media-requests | in Seerr search for a title; check Sonarr is listed under its settings and "Test" passes | results appear, test passes |
| matrix-livekit | start an Element Call from two clients | joins (this is the least certain rule, see risks) |
| tuppr | `kubectl annotate talosupgrade cluster netpol-check=1 --overwrite --dry-run=server`; `kubectl -n tuppr logs deploy/tuppr --tail=20` | succeeds, no API errors |

cert-manager DNS-01 check (staging issuer; creates and removes a TXT record through the existing Cloudflare token):

```bash
kubectl apply -f - <<'EOF'
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: netpol-dns01-check, namespace: cert-manager}
spec:
  secretName: netpol-dns01-check
  dnsNames: [netpol-check.thepugh.family]
  issuerRef: {name: letsencrypt-staging, kind: ClusterIssuer}
EOF
kubectl -n cert-manager wait --for=condition=Ready certificate/netpol-dns01-check --timeout=10m
kubectl -n cert-manager delete certificate netpol-dns01-check; kubectl -n cert-manager delete secret netpol-dns01-check
```

ceph-csi provisioner check (the provisioner creates an RBD image, which needs the OSDs):

```bash
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: netpol-rbd-check, namespace: default}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: ceph-rbd-prod
  resources: {requests: {storage: 1Gi}}
EOF
kubectl -n default wait --for=jsonpath='{.status.phase}'=Bound pvc/netpol-rbd-check --timeout=3m
kubectl -n default delete pvc netpol-rbd-check
```

Certificates start renewing around 2026-12-31 (several `renewalTime`s fall on that day), so the DNS-01 rule is not hypothetical.

## Spotting a wrongly blocked flow fast

A blocked flow is a **silent drop**: connections hang until a client timeout, they do not fail with "refused". Symptoms are timeouts, `TargetDown`, `Degraded` ArgoCD applications and 504s from ingress-nginx.

1. `deny_summary 5m` (defined in Phase 1) names the pods and the post-DNAT port. Run it first.
2. Map the line to a policy: `egress` lines need a rule in the source namespace's policies, `ingress` lines a rule in the destination's. `dstPod=external` with a `192.168.160.x` address is a node or the API server (`:6443`); a `10.x` address with `external` is a node-side interface.
3. Confirm from the client's side with `np_probe <namespace> - '<command>'`.
4. Cross-check with Prometheus (`up == 0`) and `kubectl get events -A --field-selector type=Warning`.

## Rollback

Pick the smallest hammer that works. Each one works immediately because the agent fails open.

- **One namespace** (a rule is missing and the fix is not ready): add a temporary allow-all policy; NetworkPolicies are additive, so it lifts every restriction in that namespace and nothing else. ArgoCD does not prune an object it does not track; Tofu does not know about it.
  ```bash
  kubectl apply -n <namespace> -f - <<'EOF'
  apiVersion: networking.k8s.io/v1
  kind: NetworkPolicy
  metadata: {name: tmp-allow-all}
  spec: {podSelector: {}, policyTypes: [Ingress, Egress], ingress: [{}], egress: [{}]}
  EOF
  ```
  Delete it once the real rule has synced.
- **One node, during Phases 1-2**: remove it from the overlay's `values` and re-apply; its pods are unenforced again as soon as the agent pod exits. After Phase 3 use the namespace or whole-cluster option.
- **The whole cluster**:
  ```bash
  kubectl -n argocd scale statefulset argocd-application-controller --replicas=0   # stops selfHeal re-creating it
  kubectl -n kube-system delete daemonset kube-network-policies
  ```
  Traffic flows again as soon as the pods exit: the nftables queue rule is left behind with the `bypass` flag, so with no listener it accepts. Revert the go-live PR, then `kubectl -n argocd scale statefulset argocd-application-controller --replicas=1`. The stale `kube-network-policies` nftables table is harmless and disappears on the next node reboot or when an agent starts again. (The ApplicationSet keeps resources of a deleted Application: `preserveResourcesOnDeletion`, so reverting the PR alone does not remove the DaemonSet.)
- **Policy fixes that turned out wrong**: `git revert` through a PR; the Tofu-owned ones are `terragrunt apply` again.

## Risks to keep in mind

- The NRI socket and `/var/run/netns` host paths are only confirmed by Phase 1; a failure there degrades to a one-second unenforced window per new pod, not to an outage.
- lk-jwt-service's egress rule (Element Call token validation against the homeserver by public hostname) is inferred from the service's design, not from a captured request. If calls fail to join after enforcement, `deny_summary` will show it immediately.
- Ceph OSD egress assumes the monitors' /24 and Ceph's default port range 6800-7568.
- v1.2.0 was released on 2026-12-23. The guide's soak is the compensation; if you want more margin, run the canary node for a few days.
- Hostnames resolving to the ingress LoadBalancer IP are DNAT'ed to an ingress-nginx pod before the engine sees them, so every app that talks to Keycloak by its public name relies on its own `allow-ingress-nginx-egress`. Adding such an app without that rule is a silent break.
