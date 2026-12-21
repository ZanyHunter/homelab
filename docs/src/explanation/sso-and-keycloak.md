# Single Sign-On (Keycloak)

[Keycloak](https://www.keycloak.org/) is the identity provider for homelab services, backed by a dedicated Postgres instance. Both are Tofu-managed, split across two Terragrunt units (see [Terragrunt Units](./terragrunt-units.md)): `keycloak-infra` (`tofu/modules/keycloak-infra/`) stands up Postgres and Keycloak itself, and `keycloak-realm` (`tofu/modules/keycloak-realm/`) manages the `homelab` realm and its clients via the [`keycloak` Terraform provider](https://registry.terraform.io/providers/keycloak/keycloak/latest/docs) — the same "talk to the app's own API declaratively" pattern already used for `unifi_network.this`.

---

## What's deployed

**Postgres**: a hand-rolled single-instance `StatefulSet` (not a chart — see the comment at the top of `tofu/modules/keycloak-infra/main.tf` for why), on the Ceph-backed `StorageClass` (real block storage, migrated off NFS — see [Ceph-Backed Storage](./ceph-backed-storage.md), #28) rather than the NFS-backed one everything else here uses, since Postgres's fsync/locking semantics are exactly the case that StorageClass exists for.

**Keycloak**: the [codecentric/keycloakx](https://github.com/codecentric/helm-charts/tree/master/charts/keycloakx) chart. Chosen over Bitnami's chart for the same pinned-version reason as MinIO (see `tofu/modules/backup/main.tf`). The server image tag is pinned separately from the chart (`keycloak_version` in `env.hcl`), so a security release doesn't have to wait for a chart release. A Keycloak minor-version upgrade can change the database schema and cannot be rolled back, so take a Velero backup and a `pg_dump` of the `keycloak` database first. Reachable at:

{{#tabs global="domain" }}
{{#tab name="Production" }}
`https://keycloak.thepugh.family`
{{#endtab }}
{{#tab name="Development" }}
`https://keycloak.dev.thepugh.family`
{{#endtab }}
{{#endtabs }}

**Realm**: `homelab`, with a bootstrap admin account (`admin` / a Tofu-generated password — `kubectl get secret -n keycloak keycloak-admin-credentials`) for the Keycloak console itself, separate from the realm's own users.

**A forward-auth demo**: [oauth2-proxy](https://oauth2-proxy.github.io/oauth2-proxy/) in front of a minimal `whoami` echo server. This exists to prove the Keycloak wiring works end-to-end, and doubles as the copy-paste template for real apps that need forward-auth (see the [Onboard a New App](../guides/onboard-a-new-app.md) guide) — it's a living reference, not a one-off smoke test that gets torn down. Reachable at:

{{#tabs global="domain" }}
{{#tab name="Production" }}
`https://sso-demo.thepugh.family`
{{#endtab }}
{{#tab name="Development" }}
`https://sso-demo.dev.thepugh.family`
{{#endtab }}
{{#endtabs }}

## Admin access

```bash
kubectl get secret -n keycloak keycloak-admin-credentials -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d
```

Log in with username `admin` at the hostname above. **This admin console stays internal/VPN-only, permanently** — even once real apps go public. See [Public Ingress via Cloudflare Tunnel](./public-ingress.md): Keycloak never gets a wildcard tunnel route, only a narrowly-scoped `/realms/homelab/*` route once a public app actually needs OIDC login, so `/admin` stays unreachable from the internet by construction.

## Trying the forward-auth demo

A test user (`demo`) exists in the `homelab` realm but is **disabled** (`keycloak_user.demo`, `enabled = false`), so the internet-reachable realm carries no standing account with a Tofu-known password. To use the demo, set `enabled = true`, apply `keycloak-realm`, and set it back afterwards:

```bash
kubectl get secret -n sso-demo sso-demo-user-credentials -o jsonpath='{.data.password}' | base64 -d
```

Visit `https://sso-demo.<domain>` (see the tabbed hostname above) from a browser on the LAN. It redirects through Keycloak login, then lands on the `whoami` page showing the request oauth2-proxy forwarded, including `X-Auth-Request-User`/`X-Auth-Request-Email` headers identifying who logged in.

## Management apps: ArgoCD and Grafana

Both authenticate through Keycloak (`tofu/modules/core-addons/main.tf`'s `helm_release.argocd`, `tofu/modules/observability/main.tf`'s `helm_release.kube_prometheus_stack`) using their own native OIDC support — no oauth2-proxy needed, the same "apps with native OIDC support" pattern used by [Immich](./immich.md) and others. Local admin login is disabled on both (`admin.enabled: "false"` for ArgoCD, `auth.basic.enabled: false` for Grafana — the latter needed alongside `auth.disable_login_form` since that alone still leaves basic-auth reachable via direct API calls).

**Access is group-based, not tied to any specific person.** A `platform-admins` Keycloak group (`tofu/modules/keycloak-realm/main.tf`'s `keycloak_group.platform_admins`) is the only thing either app's RBAC checks — ArgoCD's `policy.csv` is `g, platform-admins, role:admin`, Grafana's `role_attribute_path` checks `contains(groups[*], 'platform-admins')`. Nothing in the Tofu code names a real user. See the [Grant Platform-Admin Access](../guides/grant-platform-admin-access.md) guide for how to add someone.

Under the hood, this needs a `groups` claim in the token, which isn't included by default — `keycloak_openid_client_scope.groups` is a reusable custom client scope with a `keycloak_openid_group_membership_protocol_mapper` (configured with `full_path = false`, so the claim is the plain group name rather than `/platform-admins`), attached to both clients as an *optional* scope (`keycloak_openid_client_optional_scopes`) rather than a default one — both apps already explicitly request it (ArgoCD's `requestedScopes`, Grafana's `scopes` config), so making it default too would only risk fighting Keycloak's own built-in default-scope list for no benefit.

**Break-glass recovery**: both local admin credentials still exist (`kubectl get secret -n argocd argocd-secret -o jsonpath='{.data.admin\.password}' | base64 -d`; `kubectl get secret -n monitoring grafana-admin-credentials -o jsonpath='{.data.admin-password}' | base64 -d`) — if Keycloak itself is ever unreachable, flip `admin.enabled`/`auth.basic.enabled` back in Tofu and reapply to regain local access, then flip them off again once Keycloak's back.

**A real gotcha found live**: the ArgoCD chart ships a default `configs.cm.url` value of `https://argocd.example.com` — this is what ArgoCD actually uses to build its OIDC `redirect_uri` (not the incoming request's `Host` header), so leaving it unset produces a real "Invalid redirect URL" rejection from Keycloak on every login attempt. `configs.cm.url` is set explicitly to the real ArgoCD hostname to fix this.

## Realm security settings

Set on `keycloak_realm.homelab` and `keycloak_realm_events.homelab` (#186), so they survive a realm rebuild. `/realms/homelab/*` is reachable from the internet through the Cloudflare Tunnel, so the login page is publicly attackable.

| Setting | Value | Why |
|---|---|---|
| Brute-force detection | on, temporary lockout, 5 failures, temporary lockouts starting at 1 min and capped at 15 min, failure counter resets after 12 h | Slows password guessing without a permanent lockout that anyone could use to lock a real user out for good |
| Password policy | `length(12) and notUsername and notEmail` | NIST 800-63B favours length over complexity rules and periodic rotation. Applies at the next password change; existing passwords are not invalidated |
| SSO session | 14 days idle, 90 days max, remember-me enabled (same lifespans) | Fewer re-logins. Remember-me is what makes the cookie persistent: without it the session ends when the browser closes |
| Access token | 5 minutes | Longer sessions must not mean longer-lived bearer tokens |
| Passkeys | enabled, user verification and discoverable credential required | A passkey sign-in counts as the second factor |
| Second factor | required for `platform-admins`, then everyone once `keycloak_mfa_enforce_all` is `true` | Passwords alone are not enough on an internet-reachable login page. See [Enroll a Second Factor](../guides/enroll-second-factor.md) |
| Events | login and admin events stored 90 days, `jboss-logging` listener | Failures log at WARN to stdout, which Alloy ships to Loki; successes are stored in Keycloak's database only (admin console, Events) |

Each app also has its own session (oauth2-proxy cookie, Grafana, Immich, Vaultwarden, and so on). A long Keycloak session only removes the re-login when the app's own session lapses, so an app that still prompts often has its own lifetime to raise.

### Known gaps

- **The real client IP is not visible to Keycloak.** Events show a pod-network address (`10.244.x.0`) because ingress-nginx runs with `externalTrafficPolicy: Cluster`, which source-NATs inbound connections. Brute-force detection locks per user, not per IP, so it still works, but the audit trail cannot say where an attempt came from. Fixing it means changing the ingress-nginx Service in `core-addons`.
- **No password reset or email verification** until SMTP exists (#185).
- **Client review (2026-12-20), no changes made:** none of the 24 clients enforce PKCE, all use `web_origins = ["+"]`, and `mealie` has a path wildcard on a fixed host (`/login*`). No client uses implicit, direct-access or service-account flows. PKCE and refresh-token rotation need a per-app check that the app and oauth2-proxy handle them, so they are not switched on realm-wide.

## Adding a real app

Wiring a new app into Keycloak — whether it has native OIDC support or needs the oauth2-proxy forward-auth pattern — is covered end-to-end in the [Onboard a New App](../guides/onboard-a-new-app.md) guide.

## Upstream identity federation (deferred)

Brokering an upstream identity provider (e.g. Google) through Keycloak — so a real login could use an existing Google account instead of a Keycloak-local password — was considered as part of #32 and deliberately deferred, not implemented. Local Keycloak accounts are sufficient for a single-operator homelab today, and deferring avoids standing up a Google Cloud OAuth app/credentials for no immediate benefit. This is also why group membership (see above) is managed by hand rather than via a Tofu `keycloak_user` resource: with accounts staying local for now, there's no real automation to gain by managing them declaratively, and doing so would mean putting a real person's identity into this repo's code.

Revisit if/when more real users need access (e.g. family members) — at that point it means a Keycloak `keycloak_identity_provider` resource (or realm identity-provider config) plus a Google Cloud OAuth app/credentials.

## No bootstrap quirk anymore

This used to need a manual two-phase apply on a from-scratch rebuild: the `keycloak` provider authenticates with an admin password generated in the same apply, which the old single flat module couldn't resolve in one pass. Splitting `keycloak-infra` and `keycloak-realm` into separate Terragrunt units fixed this structurally — `keycloak-realm`'s `dependency` block on `keycloak-infra` explicitly disallows mock outputs at apply time, so `terragrunt run --all apply` blocks until Keycloak has genuinely started and its real admin password exists before generating the `keycloak` provider block with it. See [Terragrunt Units](./terragrunt-units.md). A from-scratch rebuild is a single `terragrunt run --all apply` from `tofu/live/dev/`, same as everything else — no targeting, no special first-apply step.
