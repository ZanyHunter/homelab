# Enroll a Second Factor

Keycloak's `homelab` realm asks for a second factor when someone signs in with a password (#186). What counts:

- **A passkey** (WebAuthn: a phone, a laptop's Touch ID/Windows Hello, a security key, or a password manager that stores passkeys). Signing in with a passkey skips the password and any further prompt; it already proves possession plus a PIN or biometric.
- **A TOTP code** from an authenticator app, asked after the password when no passkey was used.

After a password sign-in an enforced account is asked for its TOTP code if it has one, otherwise for its passkey, and only an account with neither is walked through TOTP setup. The password alone never lets an account add a factor.

Who must use one is staged by Tofu (`mfa_enforce_all` in `tofu/live/prod/env.hcl`):

| `keycloak_mfa_enforce_all` | Must use a second factor |
|---|---|
| `false` (initial) | Members of `platform-admins` (the group carries the `mfa-required` realm role). Anyone else who enrolled an authenticator app is still prompted. |
| `true` | Every user, except holders of the `mfa-exempt` realm role (break-glass or non-human accounts only). |

An account that has not enrolled anything yet is walked through TOTP setup at its next password sign-in; it cannot skip it.

## Enroll before it is enforced

Do this first so no one meets the prompt for the first time mid-task. Open the account console:

{{#tabs global="domain" }}
{{#tab name="Production" }}
`https://keycloak.thepugh.family/realms/homelab/account`
{{#endtab }}
{{#tab name="Development" }}
`https://keycloak.dev.thepugh.family/realms/homelab/account`
{{#endtab }}
{{#endtabs }}

1. **Signing in** → **Authenticator application** → *Set up*. Scan the QR code with an authenticator app and enter a code.
2. **Signing in** → **Passkey** → *Set up a passkey*. Register at least two (for example a phone and a laptop, or a security key kept elsewhere).
3. Sign out and back in once to check it works.

Either order works, and one factor is enough to be let in. An account with a passkey but no authenticator app is asked for the passkey after its password, so a stolen password cannot enroll a new authenticator app. An account with an authenticator app is asked for the code even if it also has a passkey; the passkey sign-in button skips the code.

The passkey is bound to the Keycloak hostname (`keycloak.thepugh.family`). If that hostname ever changes, passkeys stop working and everyone falls back to TOTP.

## Lost device or factor

- If a passkey still works on another device, sign in with that and fix the account console.
- Otherwise a realm admin removes the lost credential: Keycloak admin console (LAN/VPN only) → `homelab` realm → **Users** → the user → **Credentials** → delete the OTP or passkey. At the next password sign-in they enroll again.
- Admin console access does not depend on the `homelab` realm: the bootstrap `admin` account lives in the `master` realm and has no second factor, so it can always reset an admin locked out of `homelab`. Its password is in `kubectl get secret -n keycloak keycloak-admin-credentials`, and the console is reachable only from the LAN/VPN.

## Enforce for everyone

Only once every real account has enrolled (check **Users** → each user → **Credentials**):

1. Set `keycloak_mfa_enforce_all = true` in `tofu/live/prod/env.hcl`, open a PR, then apply `keycloak-realm`.
2. The plan should change only the two `keycloak_authentication_execution_config` resources (`mfa_enforced_role`, `mfa_optional_role`).
3. Keycloak caches those settings: the **first** sign-in after the apply can still be judged by the previous setting. Check with a second sign-in.

To undo, set it back to `false` and apply again.

## How the flow is built

`tofu/modules/keycloak-realm/mfa.tf` binds a custom browser flow, `browser-mfa`, in place of the built-in one. After the username and password form it has two conditional sub-flows:

1. **enforced**: applies to users in scope (see the table) who did not sign in with a passkey. It has three conditional steps, run in order, and the later ones only run if the earlier ones did not:
   1. the user has a TOTP credential: the OTP form;
   2. otherwise the user has a passkey: the passwordless WebAuthn authenticator as the second step;
   3. otherwise the user has neither: a *required* OTP form, which is what forces TOTP enrollment. An *alternative* OTP or WebAuthn step would instead fail the login for a user with nothing enrolled.

   Step 3 is guarded by "Condition - sub-flow executed" on steps 1 and 2. Without that guard, a user holding only a passkey would reach the required OTP form and could enroll a new authenticator app with the password alone.
2. **optional**: applies to everyone else and prompts only if they enrolled a factor, as Keycloak's own flow does. It checks for a TOTP credential or a two-factor WebAuthn credential, not for a passkey, so someone outside the enforced set with only a passkey signs in with the password alone until they are enforced.

Recovery codes are not in the flow: they would need an alternative execution next to the OTP form, which does not enroll. Use a second passkey as the spare factor instead.

Only the browser flow is changed. No client in the realm uses direct-access grants, and there is no upstream identity provider.
