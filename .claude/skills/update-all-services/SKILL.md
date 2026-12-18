---
name: update-all-services
description: Update EVERY service on the homelab prod cluster (apps/ images, Tofu/Helm add-ons, Talos/Kubernetes) to current upstream versions end to end - inventory, release-note risk review, backup gate, branch + wave PRs, user merge, ArgoCD watch, verification, docs. Use when asked to update/upgrade all services, do a version sweep, or bump versions across the cluster.
---

# update-all-services

One invocation = a complete, gated update run. You devise the plan from live evidence, execute every step you are allowed to, and hand the user exactly the steps only they can run. Prod is the only environment and merge-to-`main` deploys it (see CLAUDE.md "Standing permissions & guardrails" and "Git workflow"); this skill never loosens those rules.

Assets in this directory: `components.yaml` (every component: pin location, upstream source, notes), `scripts/inventory.py` (current vs latest), `scripts/health.sh` (read-only cluster snapshot), `runs/<date>/` (per-run handoff + research; resume from there instead of re-spawning agents).

## Hard rules
- NEVER run `terragrunt`/`tofu` against `tofu/live/prod` (deny rule) and NEVER merge a PR. Give the user exact commands and wait for pasted output.
- Any mutating `kubectl`/`helm`/`talosctl` command needs the user's explicit go-ahead. Read-only inspection is fine. Prefer git -> ArgoCD.
- No backup gate pass = no stateful bump (an app with a PVC or database). Stateless apps (no PVC, no DB: oauth2-proxy, homepage, element-web, ...) are exempt and ship first. Never cross a Postgres major; Garage only stable 2.x; MinIO frozen.
- Soak: do not adopt a release younger than 72h unless it fixes a security issue (then say so); otherwise take the previous stable. Never alpha/beta/rc/nightly.
- Pin exact versions (hotio publishes `release-<ver>`, linuxserver `<ver>`/`v<ver>-lsN`); replace `:latest`/`:release`. Do not add comments recording why a version moved (git/PR carry that).
- Floating tags: the running version is the pod `imageID`, not git. Verify every target tag exists in the registry (`docker buildx imagetools inspect`, GHCR tag API, Helm index) before editing.

## Phase 0 - Resume or start
1. `ls runs/`; if a run dir < 3 days old exists, read its `handoff.md` and `research/*.md` and continue (re-verify tags/digests first: facts rot). Otherwise create `runs/<YYYY-MM-DD>/`.
2. `git fetch && git checkout main && git pull --ff-only`. Working tree must be clean.
3. If usage/budget warnings appear: checkpoint to `runs/<date>/handoff.md` (state, findings, next steps) before anything else.

## Phase 1 - Inventory and baseline (cheap, do inline)
0. `gh pr list --state open` and read every open PR that touches files you will edit (`gh pr diff N`): earlier sessions leave real fixes unmerged (2026-12-17: #119 fixed the Gluetun crash loop, #120 the stale-backup alert, #114 retires MinIO). Do not duplicate them; say which to merge first.
1. `python3 .claude/skills/update-all-services/scripts/inventory.py` -> table of current vs latest + delta. Exit 2 = an image is pinned in `apps/` but missing from `components.yaml`: add it (pin + upstream + note) before continuing.
2. `scripts/health.sh > /tmp/health-before.txt`. Record pre-existing breakage so it is not blamed on the update.
3. Live truth beats git: Talos/Kubernetes versions come from `kubectl get nodes`, floating images from `imageID`, Helm from `helm list -A`. Flag git-vs-live drift (e.g. `env.hcl` talos_version vs nodes).

## Phase 2 - Research (parallel agents, files not chat)
Skip anything already covered by a fresh `runs/<date>/research/*.md`. Otherwise spawn read-only research agents, one per group, each writing `local://research/<group>.md` then copied to `runs/<date>/research/`: media (apps/jellyfin, arr-*, media-requests, youtube-archiver), matrix (matrix, matrix-mas, matrix-livekit), apps (the rest of apps/), platform-a (core-addons Helm), platform-b (keycloak/backup/observability/edge), talos-k8s. Cost control: ~$2-4 and 250-350K context per agent, so brief them to checkpoint on request and never to edit the repo. Execution agents (one slice -> one PR) take 8-20 min each; give each its own `git worktree add /tmp/wt-<name> -b <branch> origin/main` (a shared checkout gets clobbered), forbid cluster/minikube use and mutating kubectl in the brief, and have them write `runs/<date>/results/<name>.md`.
Per component the brief demands: current (repo path:line + live), latest stable that exists in the registry, soak applied, release notes for EVERY release between current and target, breaking/removed config keys, one-way DB migrations, min dependency versions, security fixes, cross-check against THIS repo's manifests -> exact edits (file:line -> value), risk LOW/MEDIUM/HIGH, verification hints, rollback. Output = summary table + per-component sections + `## NOT YET RESEARCHED`.

## Phase 3 - Gates, then report to the user
1. **Backup gate** (`health.sh` velero section): BSL Available, newest Completed backup < 36h old, no backups stuck `Queued`/`Deleting`, kopia repos present for every namespace holding Ceph PVCs, and a restore has been proven since the last storage change. If it fails: Wave 0 is fixing backups (Tofu change the user applies); everything stateful waits. Record the proof (backup name + completion time) in the PR.
2. Write one risk report (use `out://`): table of component | current -> target | risk | one-way migration | what the user must do manually. Lead with blockers, then HIGH items needing a decision (majors, retired projects, node platform).
3. `ask` once, batched, for decisions the evidence cannot settle (majors, order, maintenance window). Default to the conservative option and proceed on the rest.

## Phase 4 - Waves (one PR each; user merges; verify before the next)
- **W0 backups** (Tofu, user applies) -> prove a fresh backup completes and a scratch-namespace restore works.
- **W1 low-risk apps**: patch/minor, no migration, one commit per app family (`chore(apps): bump <app> to <ver>`). Start with the stateless, security-relevant ones; they do not wait for W0.
- **W2 stateful/migrating apps**: one family per PR (immich, paperless, matrix trio in dependency order, jellyfin...). Take a fresh targeted Velero backup first; note one-way migrations in the PR.
- **W3 Tofu/Helm add-ons**: PR edits `tofu/live/prod/env.hcl` + `tofu/modules/*`; user applies per unit in dependency order (`core-addons` -> `backup` -> `observability` -> `keycloak-infra` -> `keycloak-realm`), each preceded by their `plan` pasted back; CRD-bearing charts (kube-prometheus-stack, ESO, cert-manager) have their CRD steps done first. Bump `mise.toml` velero CLI = `velero_version` (env.hcl) in the same change.
- **W4 Talos/Kubernetes**: runbook only (`talosctl` by the user): one minor at a time, workers then control planes one at a time, etcd snapshot first; reconcile `env.hcl` afterwards; Helm/Argo/cert-manager wave must precede K8s hops past the add-ons' supported range.
**Merge friction:** every Tofu bump edits a line of `chart_versions` in `tofu/live/prod/env.hcl`, and git conflicts on ADJACENT lines (one line apart is fine). Put adjacent lines (for example metallb, ingress_nginx, cert_manager) in one PR with one commit each; leave the rest as drafts to rebase after the ready ones merge. Check with a scratch worktree that merges every PR branch (`git merge-tree` on old git) before telling the user an order.
**Soak is time-dependent:** re-run `date -u` and re-check publish timestamps when the PR is cut, not when the research was done (argo-cd chart 10.20.12 aged past 72h during this run).
**Rehearse the risky ones on an isolated minikube** (`KUBECONFIG=/tmp/mk.kubeconfig minikube start -p <name> --kubernetes-version=<prod's>`; never merge into ~/.kube/config): Argo CD (install old chart with this repo's values, upgrade, compare per-Application render outcomes with a throwaway age key, decrypt a test secret inside the repo-server) and ingress-nginx (export prod Ingress objects read-only, replay under old and new, run a request matrix against stub backends and diff). Pitfalls: this WSL host's `search thepugh.family` plus the wildcard record hijacks ExternalName/external lookups in the rehearsal cluster (strip the search line from the node's /etc/resolv.conf and use ClusterIP Services with manual Endpoints); `pkill -f` patterns match your own shell command line.
Each wave: branch `chore/update-<date>-<wave>` off `main`; edit; `kubectl kustomize apps/<app>/overlays/prod` for every touched app (ksops-encrypted overlays that error with "external plugins disabled" are an environment limit - use the repo-server test-build pattern from docs); `tofu fmt -check`/`tofu validate` for Tofu; `mdbook build docs`; update docs that quote old versions (grep old strings in `docs/src`); commit (Conventional Commits); `gh pr create` with the wave table, release-note links, risk, backup proof, rollback, and the user's manual/apply steps. Then STOP and ask the user to merge.

## Phase 5 - After the user merges
1. Watch `kubectl get applications -n argocd` (Synced/Healthy at the new revision), `kubectl rollout status`, pods Ready, no new restarts/Warnings. Do not hard-refresh or sync manually without go-ahead; ArgoCD polls.
2. Per-app verification from the research file's hints (health endpoint, version string in logs/API, OIDC redirect reaches Keycloak, one real function). `scripts/health.sh > /tmp/health-after.txt; diff -u` against the baseline; anything new is ours.
3. Failure => stop the wave, diagnose, propose `git revert` PR (and Velero restore if a one-way migration ran). Never leave a half-applied wave undescribed.

## Phase 6 - Close out and mature the skill
- Update docs/CLAUDE.md only for durable decisions and gotchas (pruned History style), not version chatter.
- Fold every new lesson into this file and `components.yaml` notes (pin locations, tag formats, gotchas). Keep `runs/<date>/` as the audit trail (user decides whether to commit it).
- Final message: what changed, what is live and verified, what is waiting on the user (merges, applies, node upgrades), what remains broken and why.

## Lessons baked in
- NetworkPolicies in this repo are probably not enforced: the CNI is plain Flannel (no policy engine) and the ingress-nginx namespace's default-deny egress would block its own apiserver access. Do not cite a NetworkPolicy as a mitigation until a probe pod proves it.
- Helm charts move and die: grafana/loki 7.x became the Enterprise chart (OSS is grafana-community), ceph-csi's chart is removed in 3.19, ingress-nginx is archived. Check the chart's repo/README for deprecation before bumping.
- Always `helm template` OLD and NEW with this repo's real values, not defaults: keycloakx 7.4.0 rejected `database.port = "5432"` (schema wants an integer).
- Committed `tofu/live/prod/*/.terraform.lock.hcl` files must move with a provider constraint change (regenerate in a /tmp copy of the module).
- 2026-12-17: Garage 2.4.1 breaks Velero tarball downloads (checksum header bug fixed in 2.5.0); a Velero in-memory queue leak left backups `Queued` for a month unnoticed -> backup gate must check newest *Completed* age, not just BSL Available.
- hotio publishes `release-<ver>` tags (CLAUDE.md was wrong); pinning flips pull policy to IfNotPresent.
- Proving a restore on prod (nothing else to rehearse on): after a fresh `velero backup create --from-schedule`, restore a *real* app next to the live one: pre-create the target namespace without the `argocd.argoproj.io/instance` label, `--namespace-mappings app:restore-scratch`, `--include-resources` limited to the app's PVC/pod/config kinds, and `--resource-modifier-configmap` (JSON merge patches nulling that label on every restored kind and `spec.volumeName` plus the `pv.kubernetes.io/bind-completed`, `bound-by-controller`, `volume.kubernetes.io/selected-node` annotations on the PVC; without them ArgoCD prunes the copy and the PVC stays Pending on the live PV). Compare file hashes against the live pod, noting the restored app may rewrite its own SQLite on boot. A throwaway namespace deleted and restored in place is a cheaper second check but only exercises a fresh kopia repository, not one that predates a storage change. `velero backup/restore describe` run from the laptop cannot fetch results (presigned URLs point at the in-cluster Garage service).
- Any pod with `fsGroup` on a large NFS volume must set `fsGroupChangePolicy: OnRootMismatch`, or the kubelet re-chowns every file at each start (Garage v2.6.0 sat in `ContainerCreating` for 90 minutes). Check new and bumped workloads for it before merging, and expect Garage itself to hang for minutes under heavy upload (0% CPU, tasks in uninterruptible wait) until its liveness probe restarts it.
- Simultaneous rollouts of an app and its Postgres cause 1-3 benign restarts of the app (connection refused while the database restarts); judge by the final state and the previous container's log, not the restart count.
- Node upgrades (Talos hops): never add an extension whose prerequisite is missing (qemu-guest-agent needs the VM's agent device, nut-client needs an ExtensionServiceConfig); the boot sequence stalls at `booting` and `talosctl health` and the `talos-cluster` plan fail. Check `talosctl get machinestatus` after each node. Check free disk on every node that will receive a drained node's pods before draining (kubelet stats API; `talosctl df` does not exist in 1.10): a 20 GB root disk with 6 GiB free hit DiskPressure and ImagePullBackOff.
- The Proxmox provider restarts every VM at once on a plain apply; use `-target` per VM, with the node drained first, and never untargeted. Delete leftover `Failed` pods (`--field-selector=status.phase=Failed`) after a node shutdown.
- Keep storage drivers out of the first `core-addons` apply: ceph-csi and csi-driver-nfs bumps (and Argo CD) merge only after the earlier core-addons set is applied and healthy, so each apply has one blast radius.
- Same-day security releases waive the soak rule; same-day non-security ones do not.
- `talos_version` in `env.hcl` does not upgrade nodes and must never be lowered (regenerates secrets); provider default installer/K8s versions drive what nodes get.
- ingress-nginx is archived; bump to the final release and treat migration as a separate project.
- Velero: the chart's default image trails patch releases, so `velero_version` (env.hcl) overrides `image.tag`; the mise CLI pin tracks `velero_version`, not the chart appVersion. Verify new image tags via the Docker Hub tags API when `docker buildx imagetools inspect` is rate-limited (429). PR #130 is the worked example of a Tofu wave PR (evidence, change table, operator steps, rollback, follow-ups).
- The main checkout is the working tree the user runs Terragrunt from. Never `git switch`/`checkout`/`stash` there while the user holds uncommitted files they are about to apply (secrets, `env.hcl`): do PR work in a `git worktree`. 2026-12-18: switching back to `main` reverted a freshly rotated `secrets.enc.yaml`, and the user's next `observability` apply re-applied the old Discord webhook. After any apply that depends on a secret, compare the live value (ID only) with the file.
