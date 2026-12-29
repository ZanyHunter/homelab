# NetworkPolicy audit, prod cluster (2026-12-29)

Scope: every namespace this repo manages (36) plus the four unmanaged ones. Method: manifests under `apps/` and `tofu/modules/`, live read-only `kubectl` (pods, Services, EndpointSlices, Ingresses, webhook configurations, RBAC bindings, NetworkPolicies, logs), and Prometheus' active target list (`/api/v1/targets` through the API server proxy) for the real scrape flows. Nothing was applied.

Cluster facts used: Talos 1.14.8, Kubernetes 1.36.8, Flannel v0.28.11 (vxlan, `--ip-masq`), kube-proxy, pod CIDR `10.244.0.0/16`, node subnet `192.168.160.0/27` (control planes `.3-.5`, workers `.6-.8`), API server endpoints `192.168.160.3-5:6443`.

## How the engine sees traffic (decides what a correct policy looks like)

Derived from kube-network-policies v1.2.0 source (`pkg/dataplane/controller.go`, `pkg/networkpolicy/networkpolicy.go`) and cross-checked against the cert-manager e2e fix in cert-manager/cert-manager#9753.

1. Packets are queued in `postrouting` at priority `srcnat - 5`: after kube-proxy's DNAT, before masquerade. Egress rules therefore see the **backend pod IP and container port**, never the Service ClusterIP/port. A rule written for `10.96.0.1:443` never matches the API server connection (it is `192.168.160.3-5:6443`), and a Service port 443 rule never matches a webhook that listens on 10250.
2. Source IPs are pre-masquerade: the API server calling a webhook arrives from a control-plane node IP, so `ipBlock: <node subnet>` is correct for admission webhooks.
3. Traffic opened by root-owned node processes (kubelet probes, `meta skuid 0`) is accepted; the API server runs as uid 65534 and is evaluated.
4. `hostNetwork` pods are not subject to policy (v1.2.0 skips them when building its pod set). Their endpoints are node IPs, so a pod scraping or calling them needs an `ipBlock` rule; a `podSelector`/`namespaceSelector` never matches.
5. An `ipBlock` matches **any** destination IP including pod IPs (`evaluateIPBlocks` only tests CIDR containment). `0.0.0.0/0:443` is therefore also "every pod's 443" unless the pod CIDR is excepted.
6. Only the first packet of a connection is judged (conntrack label); `--strict-mode` (default) re-evaluates established connections at most every hour.

## Findings that break something the moment enforcement turns on

| # | Namespace | Flow | Why it breaks | Fix in this PR |
|---|---|---|---|---|
| 1 | argocd, cert-manager, csi-driver-nfs (hostNetwork, unaffected), ceph-csi-rbd, external-secrets, metallb-system, monitoring, tuppr, velero | controller to API server | policies allow `10.96.0.1/32:443`; the engine sees `192.168.160.3-5:6443` | added `network_cidr:6443` beside the ClusterIP rule (core-addons, observability, backup, apps/tuppr) |
| 2 | ingress-nginx | controller watches Ingress/Service/EndpointSlice | no apiserver egress policy at all; egress only to the pod CIDR | added to `allow_apiserver_egress` set |
| 3 | cert-manager, external-secrets, metallb-system | API server to admission/conversion webhook | `allow-webhook-ingress` opens 443, webhooks listen on 10250 / 10250 / 9443 | per-namespace container ports |
| 4 | ingress-nginx | API server to Ingress admission webhook (`failurePolicy: Fail`) | no rule; container port 8443 | new `allow-webhook-ingress` on 8443. Without it every Ingress create/update (ArgoCD syncs) is rejected |
| 5 | monitoring | API server to prometheus-operator webhook (`Ignore`) | no rule; container port 10250 | new `allow-webhook-ingress` for the operator pod |
| 6 | monitoring | Prometheus scrapes apiserver (`:6443` x3), node-exporter (`:9100` x6, hostNetwork), CoreDNS (`:9153`) | only kubelet 10250, cert-manager, velero, tuppr allowed | apiserver rule (#1), new `allow-node-exporter-egress`, kube-system 9153 added |
| 7 | cloudflared | tunnel to Cloudflare edge | policy allows 443 only; the pod runs `--protocol http2` and connects to `region*.v2.argotunnel.com:7844` (log shows `ip=198.41.200.x protocol=http2`). Public Immich/Keycloak/Matrix would go down | new `allow-edge-egress` 7844/TCP |
| 8 | cert-manager | DNS-01 self check | cert-manager queries the zone's authoritative nameservers directly (no `--dns01-recursive-nameservers-only`); only 443 and cluster DNS allowed. Renewals start 2026-12-31 | new `allow-dns01-self-check-egress` 53 UDP/TCP for the controller |
| 9 | ceph-csi-rbd | provisioner create/delete RBD images | only monitors (6789/3300) allowed; librbd also talks to OSDs/mgr on 6800-7568 | new `allow-ceph-osd-egress` (public network defaults to the monitors' /24, `var.ceph.public_network` overrides) |
| 10 | arr-stack | Seerr to Sonarr/Radarr | egress exists in `media-requests`, but `arr-stack` has no matching ingress rule | new `allow-media-requests-namespace-ingress` 8989/7878 |
| 11 | media-requests | Seerr to TMDB | no internet egress; Seerr cannot search or request without TMDB | `allow-seerr-internet-egress` 443, pod-scoped |
| 12 | matrix-livekit | lk-jwt-service validates the client's OpenID token against the homeserver by public hostname | no egress except DNS | `allow-lk-jwt-ingress-nginx-egress` 443 (INFERENCE: from `LIVEKIT_FULL_ACCESS_HOMESERVERS` and lk-jwt-service's design; no request seen in logs yet) |
| 13 | argocd, monitoring | OIDC to Keycloak's public hostname | worked only because `0.0.0.0/0:443` also matches the ingress-nginx pod IP | explicit `allow-ingress-nginx-egress` rules so the internet rule can except the pod CIDR |
| 14 | tuppr | controller to API server | `allow-apiserver-egress` only had the ClusterIP; the 6443 rule existed for upgrade Jobs only | merged into `allow-apiserver-egress`; jobs-only policy and its overlay replacement removed |

## Hardening included (not breakages)

All `0.0.0.0/0` internet-egress rules (core-addons, monitoring, tuppr registry, arr-stack, arr-downloader gluetun, youtube-archiver, wikipedia, livekit STUN, media-requests) now `except` the pod CIDR (point 5). Before, e.g. ArgoCD or the torrent pod could reach every pod listening on 443 (or on any port for gluetun).

## Behaviour that stops working by design (documented intent, left alone)

| Namespace | Feature | Note |
|---|---|---|
| changedetection | fetching any watched URL | docs/self-hosted-apps.md says no internet is deliberate; the app's whole job is fetching URLs, so confirm with the owner before enforcement |
| mealie | recipe import from URL | same documented intent |
| jellyfin | online metadata/plugin catalogue | library metadata is local; plugin updates fail |
| immich | version check, first-time ML model downloads (models cached on `immich-ml-cache`) | new models cannot download |
| vaultwarden | website icons, HIBP, push relay | |
| matrix | push to the Matrix.org/Element push gateway | federation is off by design |
| actual | bank sync (SimpleFIN/GoCardless) | |

## Per-namespace table

Legend: `ok` = existing policy covers it; `FIX n` = finding n above; `inert` = hostNetwork pod, not subject to policy.

### Platform (Tofu)

| Namespace | Required flow | Covered by | Gap |
|---|---|---|---|
| argocd | DNS | allow-dns-egress | ok |
| | components talk to each other (server/repo/appset/controller/redis/dex) | allow-same-namespace | ok |
| | controllers to API server | allow-apiserver-egress | FIX 1 |
| | repo-server to GitHub/registries 443 | allow-internet-egress | ok (pod CIDR excepted) |
| | server to Keycloak (OIDC, via ingress LB) | internet rule only | FIX 13 |
| | ingress-nginx to argocd-server | allow-ingress-nginx | ok |
| cert-manager | DNS | allow-dns-egress | ok |
| | controller/cainjector/webhook to API server | allow-apiserver-egress | FIX 1 |
| | webhook from API server | allow-webhook-ingress | FIX 3 |
| | ACME + Cloudflare API 443 | allow-internet-egress | ok |
| | DNS-01 self check to authoritative NS | none | FIX 8 |
| | Prometheus scrape 9402 | allow-monitoring-ingress | ok |
| external-secrets | API server (reads keycloak-secrets, CRDs, TokenRequest) | allow-apiserver-egress | FIX 1 |
| | webhook from API server | allow-webhook-ingress | FIX 3 |
| metallb-system | controller to API server | allow-apiserver-egress | FIX 1 |
| | webhook from API server | allow-webhook-ingress | FIX 3 |
| | speaker memberlist/ARP | hostNetwork | inert |
| ingress-nginx | external 80/443 | allow-external-ingress | ok |
| | to backends (pod CIDR) | allow-backend-egress | ok (broad by design, see readiness checklist) |
| | API server watches | none | FIX 2 |
| | admission webhook from API server | none | FIX 4 |
| | DNS | allow-dns-egress | ok |
| cloudflared | to ingress-nginx 443 | allow-ingress-nginx-egress | ok |
| | to Cloudflare edge | allow-internet-egress (443) | FIX 7 |
| csi-driver-nfs | controller/node to API server and NFS server | hostNetwork | inert (policies harmless) |
| ceph-csi-rbd | provisioner to API server | allow-apiserver-egress | FIX 1 |
| | provisioner to monitors | allow-ceph-monitor-egress | ok |
| | provisioner to OSDs/mgr | none | FIX 9 |
| | node plugin | hostNetwork | inert |
| keycloak | ingress-nginx to keycloakx | allow-ingress-nginx | ok |
| | Postgres and any clustering traffic | allow-same-namespace | ok |
| | API server | not used (no SA bindings) | ok |
| sso-demo | oauth2-proxy to Keycloak via ingress, ingress to pods | allow-ingress-nginx-egress/-ingress | ok |
| keycloak-secrets, cluster-addons | no pods | | ok |
| monitoring | DNS | allow-dns-egress | ok |
| | in-namespace (Prometheus/Alertmanager/Grafana/Loki/Alloy/KSM/operator) | allow-same-namespace | ok |
| | API server (operator, KSM, Alloy log tail, Grafana sidecars, Prometheus SD, apiserver scrape) | allow-apiserver-egress | FIX 1/6 |
| | kubelet 10250 x6 | allow-kubelet-egress | ok |
| | node-exporter 9100 x6 | none | FIX 6 |
| | CoreDNS 9153 | none | FIX 6 |
| | cert-manager 9402, velero 8085, tuppr 8081 | allow-scrape-targets-egress | ok |
| | operator webhook from API server | none | FIX 5 |
| | Alertmanager to Discord, Grafana to grafana.com 443 | allow-internet-egress | ok |
| | Grafana to Keycloak | internet rule only | FIX 13 |
| | ingress-nginx to Grafana | allow-ingress-nginx | ok |
| velero | API server | allow-apiserver-egress | FIX 1 |
| | Garage 3900 | allow-garage-egress | ok |
| | Prometheus 8085 (velero + 6 node-agents) | allow-monitoring-ingress | ok |
| garage | Velero to S3 3900 | allow-velero-ingress | ok |
| minio | Velero to 9000 | allow-velero-ingress | ok (unreferenced) |

### Apps (GitOps)

| Namespace | Required flow | Covered by | Gap |
|---|---|---|---|
| actual, changedetection, homepage, immich, inventory, jellyfin, lubelogger, mealie, paperless, vaultwarden, vikunja, youtube-archiver, sso-demo | DNS, ingress from ingress-nginx, OIDC/oauth2-proxy to Keycloak through ingress-nginx, in-namespace DB/cache | base trio + allow-ingress-nginx-ingress/-egress | ok |
| homepage | siteMonitor to every public hostname | allow-ingress-nginx-egress | ok |
| jellyfin | ingress from arr-stack (8096) and media-requests (8096) | allow-*-namespace-ingress | ok |
| youtube-archiver | Pinchflat to YouTube 443 | allow-internet-egress | ok (pod CIDR excepted) |
| wikipedia | updater to download.kiwix.org 443 | allow-updater-internet-egress | ok (pod CIDR excepted) |
| matrix | Synapse to MAS (introspection) and back | allow-matrix-mas-namespace-egress/-ingress both sides | ok |
| matrix-mas | MAS to Synapse admin API, MAS to Keycloak | both sides present | ok |
| matrix-livekit | UDP 7882 from anywhere, STUN egress | allow-livekit-* | ok |
| | lk-jwt-service to homeserver (via ingress) | none | FIX 12 |
| media-requests | to Jellyfin 8096 | both sides present | ok |
| | to Sonarr/Radarr | egress only | FIX 10 |
| | to TMDB | none | FIX 11 |
| arr-stack | Sonarr/Radarr to qBittorrent 8080, proxy 8888 | both sides present (arr-downloader ingress ok) | ok |
| | Sonarr/Radarr to Jellyfin 8096 | both sides present | ok |
| | indexer/metadata/subtitle 443 | allow-internet-egress | ok (pod CIDR excepted) |
| arr-downloader | gluetun/qBittorrent to VPN + peers | allow-vpn-establishment-egress | ok (pod CIDR excepted) |
| tuppr | API server | allow-apiserver-egress | FIX 14 |
| | apid 50000 on nodes, Alertmanager 9093, registry 443 | existing | ok |
| | webhook 9443 from API server, metrics 8081 from monitoring | existing | ok (already container ports) |

### Unmanaged namespaces

`kube-system`, `kube-node-lease`, `kube-public`, `default` have no NetworkPolicies, so nothing in them is restricted in either direction (CoreDNS stays reachable). kube-network-policies only queues packets of pods selected by some policy.

## Not verified / open

- Ceph public network CIDR is inferred from the monitor addresses (192.168.150.0/24) and the OSD port range from Ceph defaults; confirm with `ceph config get mon public_network`.
- lk-jwt-service egress (FIX 12) is inferred; no request to the homeserver appears in its logs yet.
- The pre-masquerade source IP for API-server-to-webhook traffic (node IP) follows from the hook priority in the source, not from a packet capture.
- Whether the Talos host exposes `/var/run/nri/nri.sock` and `/var/run/netns` to a hostPath mount is only confirmed by the canary step in the rollout guide.
