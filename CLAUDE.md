# CLAUDE.md

Guidance for Claude Code working in this repository. Read this before making changes, and keep it updated as the infrastructure and our working agreements evolve.
Long-form design narratives, per-app details and the decision history live in `docs/src/` (Diátaxis: `guides/`, `explanation/`, `reference/`); this file holds only what an agent needs to act safely. Pointers below say where the rest is.

## What this repo is

Infrastructure-as-Code for zanyhunter's homelab, for disaster recovery: everything needed to stand up equivalent infrastructure on fresh hardware is reconstructable from this repo plus the age private key (in KeePass, see Secrets). **Prod is the only live environment.** The dev cluster is retired: there is no disposable testbed, nothing is rehearsed on a throwaway cluster, and every change lands on prod. `tofu/live/dev/` and each app's `overlays/dev/` are legacy leftovers until deleted — don't apply, verify against, or extend them, and don't add an `overlays/dev/` to a new app. Docs pages and history entries that describe dev as live are history, not procedure.

Prod is real and in active use: Immich holds real photos at `photos.thepugh.family`, Matrix is public too, and the Cloudflare API token manages real public DNS/Tunnel state. Treat prod, its data, and anything with blast radius outside the homelab as a production system. With no pre-prod, rollback is `git revert` plus restore from backups (`docs/src/explanation/backup-and-restore.md`), so a change's rollback path must be clear before it merges.

The Tofu config stays **reusable across cluster environments** (environments never share infrastructure). Environment-specific values (chart versions, NFS server/share, etc.) belong in object-typed variables in each unit's `variables.tf` (`cluster`, `chart_versions`, `nfs_storage`) with real values in `tofu/live/<env>/env.hcl` (`docs/src/explanation/terragrunt-units.md`), never hardcoded in resource blocks.

## Topology essentials

- **Compute/storage**: 3 Proxmox nodes (`pve-node-0/1/2`, i9-12900H, 64GB), hyperconverged cluster `homelab` with Ceph (`ceph-1`); 1 NFS NAS for service data, not IaC-managed.
- **Network**: Unifi, one VLAN per cluster. Prod: VLAN 1601, `192.168.160.0/27`, gateway `.1`, Talos floating control-plane VIP `192.168.160.2`, nodes numbered after it (retired dev: VLAN 1602, `192.168.160.32/27`). One per-environment `domain_name` in `env.hcl` (prod: the real apex `thepugh.family`) drives every hostname/OIDC redirect URI; a Tofu-managed wildcard DNS record (`network` unit) points at a static `ingress_ip` that `core-addons` pins ingress-nginx to (`docs/src/explanation/dns-and-hostnames.md`).
- **Domains**: `thepugh.family` is in Cloudflare (cert-manager's DNS-01 token — the one credential with blast radius outside the homelab — and the Tunnel). Docs site: `zanylights.com/homelab/` (GitHub Pages, not Cloudflare/Tofu-managed).
- **Cluster**: Talos v1.14.8 / Kubernetes v1.36.8 (as of 2026-12-18; `docs/src/guides/upgrade-talos-and-kubernetes.md`) on Proxmox VMs (`siderolabs/talos`, `bpg/proxmox`). Cluster name `prod` drives the `ceph-rbd-<cluster_name>` StorageClass and the `apps/*/overlays/<cluster_name>` path the ApplicationSet watches. Nodes `k8s-ctrl-00/01/02` + `k8s-node-00/01/02`, one of each role per Proxmox node.
- **Sizing** (`env.hcl` `node_resources`): control planes 4 vCPU/6GB (at 4GB etcd stalled), workers 8 vCPU/16GB, 40GB root disks, `cpu_type` `x86-64-v3` (cephcsi 3.18+ needs it; the hosts lack AVX-512, so no v4 images). Resize one VM at a time (`docs/src/guides/resize-cluster-nodes.md`).
- **Terragrunt units** (`tofu/modules/{network,talos-cluster,core-addons,backup,keycloak-infra,keycloak-realm,observability}/`, wired by `tofu/live/<env>/*/terragrunt.hcl`); `keycloak-realm` depends on `observability`. Full stand-up/teardown: `terragrunt run --all --non-interactive -- apply -auto-approve` (or `destroy`) from `tofu/live/<env>/`; on prod, `destroy` is real data loss and the user's call alone.
- **Add-ons**: `core-addons` installs MetalLB, ingress-nginx, cert-manager, csi-driver-nfs (default StorageClass), ceph-csi-rbd (opt-in `ceph-rbd-<cluster_name>`, for databases), ArgoCD, External Secrets Operator; cluster-level config (MetalLB pool, `ClusterIssuer`s) is GitOps-managed in `apps/cluster-addons/`. An ApplicationSet creates one `Application` per `apps/<app>/overlays/<cluster_name>`: a new app is `base/` + `overlays/prod/`, push, no Tofu change (`docs/src/explanation/gitops-app-of-apps.md`, `docs/src/guides/onboard-a-new-app.md`).
- **Subsystem pages** (`docs/src/explanation/`): `ceph-backed-storage`, `backup-and-restore` (Velero + Garage; MinIO unreferenced, retirement #114), `sso-and-keycloak`, `observability`, `network-policies`, `public-ingress`, `remote-state`, `tuppr`.

## Apps

Each app is `apps/<dir>/` as `base/` + `overlays/prod/`; default exposure is LAN/VPN only. Public today (prod `public_apps`): `photos`, `matrix`, `element`, plus Keycloak's path-scoped `/realms/homelab/*` and the Matrix apex `.well-known`. Anything else needs the `docs/src/explanation/public-ingress.md` runbook first; Homepage and Wikipedia never go public. Design: linked pages, `docs/src/reference/deployed-apps.md`, `docs/src/explanation/app-design-notes.md`.

| App | Dir | Auth | Storage | Key quirk |
| --- | --- | --- | --- | --- |
| [Immich](docs/src/explanation/immich.md) (public) | `immich` | native OIDC | Postgres (VectorChord) Ceph; media NFS | chart is a committed `helm template` render (kustomize#4381); arbitrary uid/`fsGroup` |
| Actual, Vaultwarden, Homebox | `actual`, `vaultwarden`, `inventory` | native OIDC | SQLite on Ceph | `enableServiceLinks: false` (Actual's `ACTUAL_PORT`) |
| Paperless-ngx | `paperless` | native OIDC, `platform-admins` → superuser | Postgres Ceph; documents NFS | hand-rolled `postgres:16-alpine`, uid 70 |
| changedetection.io | `changedetection` | oauth2-proxy | JSON on Ceph | first real user of the `sso-demo` template |
| [Homepage](docs/src/explanation/self-hosted-apps.md) | `homepage` | native OIDC, no claim authz | none, no Velero | pod IP in `HOMEPAGE_ALLOWED_HOSTS` for probes |
| [Wikipedia](docs/src/explanation/wikipedia-mirror.md) | `wikipedia` | none | NFS only, no Velero | updater `CronJob` needs shared `fsGroup` |
| Vikunja | `vikunja` | native OIDC | Postgres + attachments on Ceph | Postgres over SQLite, deliberately |
| Mealie | `mealie` | native OIDC, admin via `OIDC_ADMIN_GROUP` | SQLite on Ceph | `OIDC_USER_GROUP` must stay unset; uid/`fsGroup` 911 |
| LubeLogger | `lubelogger` | OIDC, literal endpoints, email-matched local accounts | SQLite on Ceph | `EnableAuth` unset on purpose (blind enable locks everyone out); `HOME=/App/data` |
| [Jellyfin](docs/src/explanation/jellyfin.md) | `jellyfin` | community SSO plugin, UI-configured | `/config` Ceph; media = static read-only `Retain` NFS PV shared with dev | `HOME=/config` |
| Pinchflat | `youtube-archiver` | oauth2-proxy | `/config` Ceph; `/downloads` static PV in `jellyfin-media/YouTube`, no Velero | digest-pinned image; egress 443 only |
| [Matrix](docs/src/explanation/matrix.md) (public: `matrix`, `element`; federation off) | `matrix` | OIDC via MAS | Postgres Ceph; media NFS; signing key Ceph | apex identity (one-way door); `.well-known` Ingress `ImplementationSpecific` |
| Matrix calling (LiveKit), MAS | `matrix-livekit`, `matrix-mas` | via Synapse; MAS is the Keycloak RP | Postgres Ceph (MAS) | LiveKit single-port UDP mux, `restricted` PSA, `matrix_calls_public_udp_forward` false; MAS↔Synapse cross-namespace NetworkPolicies |
| [*arr stack](docs/src/explanation/arr-stack.md) | `arr-stack`, `arr-downloader` | oauth2-proxy per app | SQLite Ceph; media static NFS PV | `arr-downloader` `privileged` PSA (Gluetun/Mullvad native sidecar); `arr-stack` `baseline` (hotio s6); VPN creds per-env |
| Seerr | `media-requests` | oauth2-proxy | SQLite Ceph | own namespace; setup wizard needs a real Jellyfin login |
| [tuppr](docs/src/explanation/tuppr.md) | `tuppr` | none | none | namespace `tuppr` is a trust boundary |

## Standing rules for future work

- **Velero**: every workload's Ceph-backed (`ceph-rbd-<cluster_name>`) data volume gets the `backup.velero.io/backup-volumes: <volume-name>` pod annotation, no exceptions (an audit once found four apps uncovered). NFS bulk data (Immich media, Pinchflat downloads) relies on the NAS's offsite backup only.
- **Ceph RBD stalls** (minutes, up to ~24 min, ~7×/day, #165) are tolerated, not fixed: a workload with a Ceph-backed volume has **no liveness probe or one that waits at least 30 minutes**.
- **velero CLI/server lockstep**: bump `mise.toml`'s `velero` pin in the same change as `velero_version` in `env.hcl` (currently `1.18.5`).
- **Secrets by source of truth**: ksops for secrets with no other source; ExternalSecrets Operator for a value Tofu also generates (a Keycloak client secret), since a ksops copy silently drifts. A credential that must differ per environment (WireGuard key, device identity) lives in `overlays/<env>/`, never `base/`.
- **Kustomize `replacements:` with `options.delimiter/index`** replaces the *whole* indexed segment, YAML comments included: end the token with a delimiter character and never put a literal `/` in a comment near a delimiter-targeted token.
- **`enableServiceLinks: false`** on every app pod spec (injected `<SVCNAME>_PORT` vars collide with app config).
- **oauth2-proxy**: `cookie_secret` is a raw 16/24/32-byte string (`openssl rand -hex 16`), not base64; unverified emails are rejected by default; the Ingress needs `proxy-buffer-size: "16k"`.
- **NetworkPolicy/PSA**: every managed namespace is default-deny ingress+egress with an unconditional `allow-same-namespace` plus explicit allows (other namespaces via `kubernetes.io/metadata.name`); PSA `restricted` by default, `baseline` only where an image cannot reach it, `privileged` only for `metallb-system`, `csi-driver-nfs`, `monitoring`, `arr-downloader`.
- **NetworkPolicies are NOT enforced yet** (plain Flannel has no policy engine; proven by a `homepage` pod connecting to `vaultwarden` through default-deny policies). The audited, corrected policy set is staged for enforcement by kube-network-policies v1.2.0, deployed by GitOps from `apps/kube-system/` (deliberately without `overlays/prod`: adding it is the cluster-wide go button, and the user runs the node-by-node rollout in `docs/src/guides/enable-network-policy-enforcement.md`). A policy is judged after kube-proxy's DNAT: container ports not Service ports, API server is node subnet `:6443` not `10.96.0.1:443`, an `ipBlock` also matches pod IPs, `hostNetwork` endpoints are node IPs. See `docs/src/explanation/network-policies.md`.
- **Ordering**: `cluster-addons` and `keycloak-secrets` namespaces are Tofu-owned; every Terragrunt `dependency` block needs `"destroy"` in `mock_outputs_allowed_terraform_commands`; `helm_release.ingress_nginx` needs `wait = false`; ArgoCD's `configs.cm.url` must be set for OIDC redirects.
- **New images**: check CPU baseline against the VM CPU type and user model (root-start vs non-root) against the namespace PSA first.

## Standing permissions & guardrails

- **Proxmox and Kubernetes (dev cluster)**: retired. There is no longer any environment where Claude has standing autonomy to run `terragrunt`/`tofu`/`kubectl`/`helm` freely, and no disposable cluster to test on. Don't recreate or apply `tofu/live/dev/`.
- **Proxmox and Kubernetes (prod cluster)**: the only cluster, real and in active use, so the user is intentionally the only one running Tofu against it — and with changes now going straight to prod, that restraint matters more, not less. For Tofu this is enforced technically, not just by instruction: `.claude/settings.json` denies four `Bash(...)` patterns (`*terragrunt*tofu/live/prod*`, `*tofu/live/prod*terragrunt*`, `*tofu *tofu/live/prod*`, `*tofu/live/prod*tofu *`), each requiring both the path and a `terragrunt`/`tofu` keyword, so any such command referencing `tofu/live/prod/` — including read-only `plan`/`output` — is blocked outright (verified live for both `cd`-based and `--terragrunt-working-dir`-based invocations). When a change needs a plan, apply, or output from prod, ask the user to run it and paste the result. That rule is pattern-matched on the command string, not a hard stop, and this instruction holds whether or not a given command would trip it. `kubectl`/`helm` aren't covered by the rule, and with dev gone every one of them hits prod: read-only inspection (`get`, `describe`, `logs`, `top`) is fine, but anything that mutates cluster state (`apply`, `delete`, `patch`, `scale`, `rollout restart`, `helm install`/`upgrade`/`uninstall`, etc.) needs the user's explicit go-ahead first — prefer changing git and letting ArgoCD sync it, since `selfHeal` reverts manual edits anyway. The planned per-environment sops/age key split (so prod's secrets couldn't be decrypted from this machine at all) was never implemented and now has no second environment to split against — revisit if a hard cryptographic barrier is still wanted.
- **Talos/Kubernetes version bumps (tuppr)**: `spec.talos.version` and `spec.kubernetes.version` in `apps/tuppr/overlays/prod/upgrades.yaml` are the go button for a node roll. Never change either in a PR that is about anything else, never merge a PR that changes them without the operator's explicit go-ahead naming the window, and check the prerequisites in `docs/src/guides/upgrade-talos-and-kubernetes.md` (fresh Velero backup, etcd snapshot for a minor, add-on versions) first. An update sweep proposes these PRs; it does not merge them on its own authority.
- **Unifi**: do **not** author or apply changes to Unifi-managed Tofu resources (currently `unifi_network.this`, in the `network` unit, and the `unifi` provider block) that change what's actually deployed — new Unifi resources, address space changes, or any other config change — without asking the user first. It does **not** mean avoiding the files entirely: read-only operations (`tofu plan`) and mechanical formatting (`tofu fmt` and similar tools) are fine even if they happen to touch a line inside a Unifi resource block, since those don't change intent or behavior. **Exception, explicitly authorized**: each cluster (prod today, plus the retired dev's) has exactly one Unifi VLAN tied to that cluster's own lifecycle — standing it up or tearing it down as part of a normal cluster destroy/recreate cycle is pre-approved and needs no per-instance sign-off or `-target` workaround, as long as its configuration doesn't change in the process (prod's is still subject to the prod guardrail above).
- **Cloudflare/DNS**: same ask-first treatment as Unifi. The token controls a real domain; cert-manager's existing use of it (DNS-01 challenges) is already approved and needs no further confirmation, but any new Cloudflare-related Tofu resource or config change should be proposed and confirmed before applying.
- **Everything else** (docs, non-secret Tofu resources, CI config, etc.): normal judgment — no special standing restriction beyond the git workflow below.

## Git workflow

- **Commit messages**: Conventional Commits, always (`feat:`, `fix:`, `docs:`, `chore:`, etc., with a scope where it adds clarity, e.g. `feat(tofu): ...`). Split unrelated concerns into separate, self-consistent commits rather than one large commit — each commit should leave the repo in a valid state.
- **Straight to prod** (supersedes the two-stage `development → main` pipeline, #51, which went away with the dev cluster): work is `feature branch → PR → main`. `main` is what prod's ArgoCD tracks (`gitops.revision = "main"` in `tofu/live/prod/env.hcl`) with automated sync (`prune` + `selfHeal`), so **merging a PR that touches `apps/` deploys it to the live cluster** — nothing sits between the merge and prod. Never push directly to `main`; it's protected by a real GitHub ruleset (not just this instruction) requiring a PR to merge. Tofu module/`env.hcl` changes take the same PR path, but `terragrunt apply` is a separate manual step only the user runs against prod and isn't tied to any git ref — merged Tofu code can be ahead of what's applied, so say in the PR what still needs applying. The `development` branch, its ruleset, and dev's ArgoCD tracking of it are retired: don't base or target anything on `development`.
- **Verification and rollback without a dev cluster**: nothing is rehearsed live before it reaches prod, so check what can be checked locally before opening the PR — `kubectl kustomize apps/<app>/overlays/prod` for `apps/` changes (overlays carrying ksops-encrypted secrets need the ksops plugin to render), `tofu fmt`/`tofu validate` for Tofu, `mdbook build docs` for docs — and know the rollback before merging. Rollback is a `git revert` through a PR (ArgoCD syncs it back) plus, where data is involved, a restore from backup: Velero covers object definitions and every Ceph-backed volume (the standing annotation rule in the Backup bullet), while NFS-backed bulk data (Immich's media library, Pinchflat's downloads, ...) isn't annotated for File System Backup and relies on the NAS's own offsite backup — see `docs/src/explanation/backup-and-restore.md`. A revert does not undo a data migration the new version already ran on its volume, so for a version bump of a stateful app (Immich, Keycloak, any Postgres image, ...) confirm a recent successful Velero backup exists first.
- **Branch naming**: `type/short-description` (e.g. `feat/argocd-app-of-apps`, `docs/dns-guide`), mirroring the commit type. Base every feature branch off `main`.
- Open PRs with `gh pr create`. Wait for the user to review and merge — do not merge PRs unilaterally; a merge to `main` is a deploy to prod.

## Secrets management

Provider credentials (Proxmox, Unifi, Cloudflare) live encrypted at `tofu/secrets.enc.yaml`, committed to git. Encrypted with SOPS, recipient is a single age keypair.

- **Decryption**: Terraform reads the file automatically via the `carlpett/sops` provider at plan/apply time — no manual decrypt step needed for normal Tofu usage. Since the Terragrunt refactor, the actual `data "sops_file"` block is generated per-unit from `tofu/live/root.hcl`'s `secrets_tf` local, only into the units that need decrypted credentials (`network`, `talos-cluster`, `core-addons`, `observability`) — see `docs/src/explanation/terragrunt-units.md`.
- **Manual edit**: `sops tofu/secrets.enc.yaml` (opens decrypted in `$EDITOR`, re-encrypts on save).
- **The age private key** lives at `~/.config/sops/age/keys.txt` on this machine (mode 600) — that's the default lookup path for both `sops` and the Terraform provider. It is **not** in git and never should be.
- **Disaster recovery for the key itself**: the private key is backed up in the user's KeePass file, which is itself stored offsite separately from this repo. If this machine is lost, recover the key from KeePass and place it back at `~/.config/sops/age/keys.txt` before running `tofu` commands.
- **Design note**: this is a single age key covering all secrets (Proxmox, Unifi, Cloudflare) — an honor-system boundary, not a technical one. We considered splitting Unifi/Cloudflare into a separately-keyed file so Claude could be structurally prevented from touching them, and decided against it: the user has a fresh full Unifi backup, so the blast radius of an honor-system violation is a few minutes of restore time. Revisit this if that risk tolerance changes.
- **GitOps secrets (ksops)**: ArgoCD's repo-server holds the same age key (a `kubernetes_secret` in `argocd`, `core-addons`) to decrypt SOPS manifests under `apps/` via [ksops](https://github.com/viaduct-ai/kustomize-sops), so the key also lives as a live Secret in prod (accepted, single operator). `docs/src/explanation/gitops-app-of-apps.md`.
- **ExternalSecrets Operator (#42)**: mirrors Secrets Tofu writes into `keycloak-secrets` into each app's namespace; its `ClusterSecretStore` RBAC is read-only on that namespace only. A secret nested in a larger document uses `spec.target.template`. Its CRDs are applied outside Helm (`installCRDs = false` + `local-exec`): flipping that on a live release prunes the CRDs and cascades away every `ExternalSecret`.

## Toolchain

All CLIs are version-pinned in `mise.toml` and installed via **[mise](https://mise.jdx.dev/)** (`mise trust && mise install`; `mise exec -- <cmd>` if not on `PATH`). Bump a pin as a deliberate `mise.toml` edit.

- **OpenTofu** (not Terraform) driven by **Terragrunt**: run `terragrunt ...` from `tofu/live/<env>/<unit>/` (or `tofu/live/<env>/` for `run --all`), not `tofu` directly. State is a `local` backend under `tofu/state/`, an SMB mount of a NAS share that must be mounted before `terragrunt init`, or Tofu silently creates fresh empty state (`docs/src/explanation/remote-state.md`).
- **sops** + **age** for secrets (see Secrets management).
- **gh CLI** — authenticate as ZanyHunter over HTTPS after install (`gh auth login`; mise only manages the binary, not the auth session). Used for the branch/PR workflow (see Git workflow below).
- **mdBook** v0.5+ with **mdbook-tabs** (built via mise's `cargo:` backend, hence the pinned `rust`); source `docs/src/`, `docs/book/` gitignored, preview with `mdbook build docs`. `{{#tabs}}`/`{{#tab}}` only works as a standalone top-level block, never inside a list item or mid-paragraph.
- **kubectl** is pinned near the cluster's Kubernetes version (±1 minor). LAN reachability to `192.168.160.0/27` is confirmed from here; if `ping`/`kubectl` fail, suspect a stale `~/.kube/config` (the CA regenerates on every rebuild) and ask the user to refresh it (`terragrunt output -raw kube_config` from `tofu/live/prod/talos-cluster/`; the prod deny rule blocks Claude from running it). `~/.kube/config` points at prod, so every `kubectl`/`helm` command is a prod command. `core-addons` also shells out to `kubectl` (`null_resource.external_secrets_crds`) and fails without it on `PATH`.
- **velero CLI** — pinned in `mise.toml`, **must be kept in lockstep with `velero_version`** in `tofu/live/<env>/env.hcl`: that value pins the Velero server image (overriding the Helm chart's own, older default `appVersion`, which lacks the backup-queue fix), currently `1.18.5`, `mise.toml`'s current pin — a mismatched CLI can still work day-to-day but isn't guaranteed compatible with the server. When bumping `velero_version`, bump `mise.toml`'s `velero` pin to match in the same change. See `docs/src/explanation/backup-and-restore.md`.

## Tasking workflow

GitHub Issues are the backlog (one per larger refactor/feature, with a subtask checklist) and the durable state across sessions. Claude has no passive awareness of GitHub activity: to task it, point it at an issue number; it runs `gh issue view`, does the work locally (secrets and LAN access), opens a PR against `main`, and comments back on the issue linking the PR (or closes it once merged).

## Code comments

The code speaks for itself. Limit comments: don't add comments or docs paragraphs recording why a version was bumped or what changed — git history and PRs carry that. Comment only non-obvious constraints a future reader couldn't infer from the code.

## Documentation

Keep `docs/src/` in sync with infrastructure changes as part of the same change/PR — when a Tofu change alters operational procedure or adds/changes a subsystem, update the relevant mdBook page(s) alongside it rather than letting docs drift.

Structure is Diátaxis under `docs/src/`: **`guides/`** task how-tos (a new subsystem's architecture does not belong here; add a step or link out), **`explanation/`** one unnumbered page per subsystem for the "why" and real gotchas, **`reference/`** dry lookups (extend a table such as `reference/deployed-apps.md`), **`tutorials/`** a deliberate stub. Register new pages in `docs/src/SUMMARY.md`. A push to `main` publishes to `gh-pages`; each PR gets a preview at `zanylights.com/homelab/pr-preview/pr-<N>/`.

## Known gaps / roadmap

Worth revisiting as this repo matures further:

- **Partial CI** — `.github/workflows/validate.yml` runs `tofu fmt`/`validate`, prod kustomize renders + kubeconform, the docs build and actionlint on PRs (not required checks). No `tofu plan` in CI: it needs the age key and provider credentials, which stay off GitHub; see `docs/src/explanation/gitops-app-of-apps.md`.
- **No pre-prod environment** — dev is retired, so every change reaches prod without a live rehearsal; the safety net is the rollback path in the Git workflow section, which is only as good as backup coverage. Prod's default `BackupStorageLocation` points at Garage (cutover from MinIO, #108, done); MinIO is still deployed but unreferenced until retired. Backups silently stopped on 2026-11-15, so check the newest *Completed* backup's age, not just that the location is `Available`. A backup and restore were verified on prod on 2026-12-18; any change to the backup path needs that same proof.
- **NAS is not IaC-managed** — manual today.
- **Single age key covers all secrets** — see Secrets management design note above.
- **Public apps**: see Apps; every other app still needs its own pass through `docs/src/explanation/public-ingress.md`.

## Durable lessons

One line each; the former History section is verbatim in `docs/src/explanation/history.md`.

- Tofu state must not live on infrastructure the config creates; backend blocks cannot take variables — [remote-state](docs/src/explanation/remote-state.md).
- Backups silently stopped for weeks once; pointing the default `BackupStorageLocation` at an empty store makes Velero delete every existing `Backup` object — [backup-and-restore](docs/src/explanation/backup-and-restore.md).
- Replacing a StatefulSet `volumeClaimTemplate` reuses the old PVC on the old StorageClass; fresh Ceph RBD volumes are root-owned and need `fsGroup` — [ceph-backed-storage](docs/src/explanation/ceph-backed-storage.md).
- Cloudflare free Universal SSL covers one subdomain level; Keycloak rejects unregistered `redirect_uri`s — [public-ingress](docs/src/explanation/public-ingress.md).
- Changing a GitOps value in `env.hcl` reaches the cluster only when `core-addons` is re-applied; Talos upgrades have their own gotchas — [history](docs/src/explanation/history.md), [upgrade guide](docs/src/guides/upgrade-talos-and-kubernetes.md).
- ingress-nginx ≥4.12 rejects `pathType: Prefix` on a path with a literal `.`; Ingress backends cannot cross namespaces (`ExternalName`); QR login needs MAS — [matrix](docs/src/explanation/matrix.md).
- Static NFS PVs: exports do not cross ZFS dataset boundaries and world-unreadable files block non-root pods; set `HOME` onto the PVC for ASP.NET Core apps — [jellyfin](docs/src/explanation/jellyfin.md).
- Gluetun must be a native sidecar (`initContainers` + `restartPolicy: Always` + `startupProbe`) or qBittorrent binds before the tunnel; Proton free blocks P2P; edit qBittorrent's config only with the pod scaled to 0 — [arr-stack](docs/src/explanation/arr-stack.md).
- tuppr needs two PRs (control-plane `kubernetesTalosAPIAccess` via Tofu first, then `apps/tuppr/`) — [tuppr](docs/src/explanation/tuppr.md).
