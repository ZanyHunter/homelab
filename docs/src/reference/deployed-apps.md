# Deployed Apps

All hostnames below are on the `thepugh.family` apex — see [DNS and Ingress Hostnames](../explanation/dns-and-hostnames.md) for how the domain is derived. Immich is the only app in the list below publicly exposed today (`photos.thepugh.family`) — see [Public Ingress via Cloudflare Tunnel](../explanation/public-ingress.md) and the [Public Exposure Readiness Checklist](../guides/public-exposure-readiness-checklist.md) before adding another.

## Cluster add-ons

| App | Hostname | Auth | Notes |
| --- | --- | --- | --- |
| ArgoCD | `argocd.thepugh.family` | Keycloak OIDC, `platform-admins` group | [SSO and Keycloak](../explanation/sso-and-keycloak.md) |
| Keycloak | `keycloak.thepugh.family` | Local admin account | Internal/VPN-only, permanently — never gets a public tunnel route |
| Grafana | `grafana.thepugh.family` | Keycloak OIDC, `platform-admins` group | [Observability](../explanation/observability.md) |
| [tuppr](../explanation/tuppr.md) | none (no Ingress) | — | Talos/Kubernetes upgrade controller; `TalosUpgrade`/`KubernetesUpgrade` in `apps/tuppr/overlays/prod/upgrades.yaml` |
| sso-demo (`whoami`) | `sso-demo.thepugh.family` | oauth2-proxy forward-auth | Living reference deployment, not a throwaway — the template for changedetection.io below |

## Real apps

| App | Hostname | Database | Storage | Auth |
| --- | --- | --- | --- | --- |
| [Immich](../explanation/immich.md) | `photos.thepugh.family` | Postgres (VectorChord), `ceph-rbd-prod` | Media: `nfs-prod` | Keycloak OIDC (native) |
| [Actual Budget](../explanation/self-hosted-apps.md) | `actual.thepugh.family` | SQLite (bundled) | 5Gi, `ceph-rbd-prod` | Keycloak OIDC (native) |
| [Paperless-ngx](../explanation/self-hosted-apps.md) | `paperless.thepugh.family` | Postgres, `ceph-rbd-prod` (10Gi) | Media: `nfs-prod` (100Gi) | Keycloak OIDC (native), `platform-admins` → Django superuser |
| [Vaultwarden](../explanation/self-hosted-apps.md) | `vaultwarden.thepugh.family` | SQLite (bundled) | 5Gi, `ceph-rbd-prod` | Keycloak OIDC (native, SSO-only) |
| [Homebox](../explanation/self-hosted-apps.md) | `inventory.thepugh.family` | SQLite (bundled) | 2Gi, `ceph-rbd-prod` | Keycloak OIDC (native) |
| [changedetection.io](../explanation/self-hosted-apps.md) | `changedetection.thepugh.family` | None (flat JSON) | 5Gi, `ceph-rbd-prod` | oauth2-proxy forward-auth |
| [Homepage](../explanation/self-hosted-apps.md) | `homepage.thepugh.family` | None | None — config is a `ConfigMap` | Keycloak OIDC (native) |
| [Wikipedia Mirror (Kiwix)](../explanation/wikipedia-mirror.md) | `wikipedia.thepugh.family` | None | 320Gi, `nfs-prod` | None — open on LAN/VPN |
| [Vikunja](../explanation/self-hosted-apps.md) | `projects.thepugh.family` | Postgres, `ceph-rbd-prod` (5Gi) | Attachments: 2Gi, `ceph-rbd-prod` | Keycloak OIDC (native) |
| [Mealie](../explanation/self-hosted-apps.md) | `recipes.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi, DB + images combined) | None — combined with DB above | Keycloak OIDC (native) |
| [LubeLogger](../explanation/self-hosted-apps.md) | `lubelogger.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi, DB + documents combined) | None — combined with DB above | Keycloak OIDC (native) |
| [Jellyfin](../explanation/jellyfin.md) | `jellyfin.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (10Gi) | Media: static NFS PV, `truenas.thepugh.family:/mnt/Main/jellyfin-media` (read-only) | Keycloak OIDC via community plugin (admin-UI configured, no env var) |
| [Pinchflat](../explanation/self-hosted-apps.md) | `youtube.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi) | Videos: static NFS PV into `jellyfin-media/YouTube` | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Sonarr](../explanation/arr-stack.md) | `sonarr.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi) | Media: static NFS PV shared with Radarr/qBittorrent (`jellyfin-media`) | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Radarr](../explanation/arr-stack.md) | `radarr.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi) | Media: static NFS PV shared with Sonarr/qBittorrent (`jellyfin-media`) | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Prowlarr](../explanation/arr-stack.md) | `prowlarr.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi) | None — indexer manager only | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [qBittorrent](../explanation/arr-stack.md) | `qbittorrent-arr.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi) | Downloads: static NFS PV (`jellyfin-media/Downloads`) | Keycloak OIDC via oauth2-proxy (forward-auth); all traffic routed through Gluetun/Mullvad VPN (Switzerland) — the one `privileged`-PSA app namespace in this repo. Confirmed live with real downloads in progress; see the explanation page |
| [Byparr](../explanation/arr-stack.md) | None — internal only | None | None | None — internal service only, Prowlarr's indexer-proxy connection is the only consumer |
| [Bazarr](../explanation/arr-stack.md) | `bazarr.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi) | Media: shares Sonarr/Radarr's `arr-media-rw` mount | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Tdarr](../explanation/arr-stack.md) | `tdarr.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi) | Media: shares Sonarr/Radarr's `arr-media-rw` mount; cache: `nfs-prod` (100Gi) | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Seerr](../explanation/arr-stack.md) | `seerr.thepugh.family` | SQLite (bundled), `ceph-rbd-prod` (5Gi) | None | Keycloak OIDC via oauth2-proxy (forward-auth); own `media-requests` namespace, not part of `arr-stack`. Initial Jellyfin sign-in/setup wizard not yet completed — needs a real Jellyfin account, see the explanation page |
| [Matrix (Synapse)](../explanation/matrix.md) | `matrix.thepugh.family` + `element.thepugh.family` + bare `thepugh.family` (`/.well-known/matrix/client` only) | Postgres, `ceph-rbd-prod` (10Gi) | Media: `nfs-prod` (30Gi); signing key: 1Gi, `ceph-rbd-prod` | Keycloak OIDC (native); `matrix`/`element` are public, federation off |
| [Matrix real-time calling (LiveKit)](../explanation/matrix.md#real-time-calling-element-call--matrixrtc) | `matrix-calls.thepugh.family` | None | None — LiveKit's config is a ksops `Secret` | Delegated via Synapse's own OIDC session; authenticated calling only, no anonymous joining yet; LAN/VPN-only, no public exposure |
| [Matrix Authentication Service (MAS)](../explanation/matrix.md#matrix-authentication-service-mas) | `matrix-auth.thepugh.family` | Postgres, `ceph-rbd-prod` (5Gi) | None | Keycloak OIDC (MAS is the OIDC Relying Party, not Synapse); enables QR code sign-in |

To add another app, see the [Onboard a New App](../guides/onboard-a-new-app.md) guide.
