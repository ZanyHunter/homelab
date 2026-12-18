# Deployed Apps

All hostnames below use `dev`'s domain suffix (`dev.thepugh.family`) — see [DNS and Ingress Hostnames](../explanation/dns-and-hostnames.md) for how the suffix is derived per environment, and the tabbed blocks on individual pages for the production form. Immich is the only app in the list below publicly exposed today, on prod only (`photos.thepugh.family`) — see [Public Ingress via Cloudflare Tunnel](../explanation/public-ingress.md) and the [Public Exposure Readiness Checklist](../guides/public-exposure-readiness-checklist.md) before adding another.

## Cluster add-ons

| App | Hostname | Auth | Notes |
| --- | --- | --- | --- |
| ArgoCD | `argocd.dev.thepugh.family` | Keycloak OIDC, `platform-admins` group | [SSO and Keycloak](../explanation/sso-and-keycloak.md) |
| Keycloak | `keycloak.dev.thepugh.family` | Local admin account | Internal/VPN-only, permanently — never gets a public tunnel route |
| Grafana | `grafana.dev.thepugh.family` | Keycloak OIDC, `platform-admins` group | [Observability](../explanation/observability.md) |
| [tuppr](../explanation/tuppr.md) | none (no Ingress) | — | Talos/Kubernetes upgrade controller; `TalosUpgrade`/`KubernetesUpgrade` in `apps/tuppr/overlays/prod/upgrades.yaml` |
| sso-demo (`whoami`) | `sso-demo.dev.thepugh.family` | oauth2-proxy forward-auth | Living reference deployment, not a throwaway — the template for changedetection.io below |

## Real apps

| App | Hostname | Database | Storage | Auth |
| --- | --- | --- | --- | --- |
| [Immich](../explanation/immich.md) | `photos.dev.thepugh.family` | Postgres (VectorChord), `ceph-rbd-dev` | Media: `nfs-dev` | Keycloak OIDC (native) |
| [Actual Budget](../explanation/self-hosted-apps.md) | `actual.dev.thepugh.family` | SQLite (bundled) | 5Gi, `ceph-rbd-dev` | Keycloak OIDC (native) |
| [Paperless-ngx](../explanation/self-hosted-apps.md) | `paperless.dev.thepugh.family` | Postgres, `ceph-rbd-dev` (10Gi) | Media: `nfs-dev` (100Gi) | Keycloak OIDC (native), `platform-admins` → Django superuser |
| [Vaultwarden](../explanation/self-hosted-apps.md) | `vaultwarden.dev.thepugh.family` | SQLite (bundled) | 5Gi, `ceph-rbd-dev` | Keycloak OIDC (native, SSO-only) |
| [Homebox](../explanation/self-hosted-apps.md) | `inventory.dev.thepugh.family` | SQLite (bundled) | 2Gi, `ceph-rbd-dev` | Keycloak OIDC (native) |
| [changedetection.io](../explanation/self-hosted-apps.md) | `changedetection.dev.thepugh.family` | None (flat JSON) | 5Gi, `ceph-rbd-dev` | oauth2-proxy forward-auth |
| [Homepage](../explanation/self-hosted-apps.md) | `homepage.dev.thepugh.family` | None | None — config is a `ConfigMap` | Keycloak OIDC (native) |
| [Wikipedia Mirror (Kiwix)](../explanation/wikipedia-mirror.md) | `wikipedia.dev.thepugh.family` | None | 5Gi, `nfs-dev` (prod: 320Gi) | None — open on LAN/VPN |
| [Vikunja](../explanation/self-hosted-apps.md) | `projects.dev.thepugh.family` | Postgres, `ceph-rbd-dev` (5Gi) | Attachments: 2Gi, `ceph-rbd-dev` | Keycloak OIDC (native) |
| [Mealie](../explanation/self-hosted-apps.md) | `recipes.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi, DB + images combined) | None — combined with DB above | Keycloak OIDC (native) |
| [LubeLogger](../explanation/self-hosted-apps.md) | `lubelogger.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi, DB + documents combined) | None — combined with DB above | Keycloak OIDC (native) |
| [Jellyfin](../explanation/jellyfin.md) | `jellyfin.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (10Gi) | Media: static NFS PV, `truenas.thepugh.family:/mnt/Main/jellyfin-media` (shared with prod, read-only) | Keycloak OIDC via community plugin (admin-UI configured, no env var) |
| [Pinchflat](../explanation/self-hosted-apps.md) | `youtube.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi) | Videos: `nfs-dev` (20Gi, prod: 500Gi) | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Sonarr](../explanation/arr-stack.md) | `sonarr.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi) | Media: static NFS PV shared with Radarr/qBittorrent (dev: isolated test path; prod: `jellyfin-media`) | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Radarr](../explanation/arr-stack.md) | `radarr.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi) | Media: static NFS PV shared with Sonarr/qBittorrent (dev: isolated test path; prod: `jellyfin-media`) | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Prowlarr](../explanation/arr-stack.md) | `prowlarr.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi) | None — indexer manager only | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [qBittorrent](../explanation/arr-stack.md) | `qbittorrent-arr.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi) | Downloads: static NFS PV (dev: isolated test path; prod: `jellyfin-media/Downloads`) | Keycloak OIDC via oauth2-proxy (forward-auth); all traffic routed through Gluetun/Mullvad VPN (Switzerland) — the one `privileged`-PSA app namespace in this repo. Confirmed live with real downloads in progress; see the explanation page |
| [Byparr](../explanation/arr-stack.md) | None — internal only | None | None | None — internal service only, Prowlarr's indexer-proxy connection is the only consumer |
| [Bazarr](../explanation/arr-stack.md) | `bazarr.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi) | Media: shares Sonarr/Radarr's `arr-media-rw` mount | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Tdarr](../explanation/arr-stack.md) | `tdarr.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi) | Media: shares Sonarr/Radarr's `arr-media-rw` mount; cache: `nfs-dev` (100Gi) | Keycloak OIDC via oauth2-proxy (forward-auth) |
| [Seerr](../explanation/arr-stack.md) | `seerr.dev.thepugh.family` | SQLite (bundled), `ceph-rbd-dev` (5Gi) | None | Keycloak OIDC via oauth2-proxy (forward-auth); own `media-requests` namespace, not part of `arr-stack`. Initial Jellyfin sign-in/setup wizard not yet completed — needs a real Jellyfin account, see the explanation page |
| [Matrix (Synapse)](../explanation/matrix.md) | `matrix.dev.thepugh.family` + `element.dev.thepugh.family` + bare `dev.thepugh.family` (`/.well-known/matrix/client` only) | Postgres, `ceph-rbd-dev` (10Gi) | Media: `nfs-dev` (30Gi); signing key: 1Gi, `ceph-rbd-dev` | Keycloak OIDC (native); prod's `matrix`/`element` are public, federation off |
| [Matrix real-time calling (LiveKit)](../explanation/matrix.md#real-time-calling-element-call--matrixrtc) | `matrix-calls.dev.thepugh.family` | None | None — LiveKit's config is a ksops `Secret` | Delegated via Synapse's own OIDC session; authenticated calling only, no anonymous joining yet; LAN/VPN-only, no public exposure |
| [Matrix Authentication Service (MAS)](../explanation/matrix.md#matrix-authentication-service-mas) | `matrix-auth.dev.thepugh.family` | Postgres, `ceph-rbd-dev` (5Gi) | None | Keycloak OIDC (MAS is the OIDC Relying Party, not Synapse); enables QR code sign-in |

To add another app, see the [Onboard a New App](../guides/onboard-a-new-app.md) guide.
