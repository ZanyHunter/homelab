# --- Second factor for the homelab realm (#186) ------------------------------
# Passkeys are the first-factor-plus: a passkey sign-in already proves
# possession and user verification, so "Condition - credential" skips 2FA after
# one. Everyone who signs in with a password must also prove a second factor,
# and the password alone must never be enough to add one:
#   - has a TOTP credential: OTP form (a user with both factors is asked for TOTP);
#   - else has a passkey: the passwordless WebAuthn authenticator as second step;
#   - else has neither: a REQUIRED OTP form, which triggers the CONFIGURE_TOTP
#     required action (ALTERNATIVE executions do not, they fail the login with an
#     AuthenticationFlowException — found in a local rehearsal).
# An OTP form that is reachable by a user who already holds a passkey would let
# the password enroll a new authenticator, so the enrollment step only runs when
# neither earlier step did ("Condition - sub-flow executed").
#
# Rollout is staged by one role, not by editing the flow:
#   mfa_enforce_all = false: users holding realm role "mfa-required" (the
#     platform-admins group carries it) must use a second factor.
#   mfa_enforce_all = true: everyone must, except holders of "mfa-exempt".
# Users outside the enforced set who enrolled TOTP anyway are still prompted.
#
# Lost-factor recovery: sign in with a passkey, or reset the user's
# credentials from the Keycloak admin console (master realm admin, LAN only).
# See docs/src/guides/enroll-second-factor.md.

resource "keycloak_role" "mfa_required" {
  realm_id    = keycloak_realm.homelab.id
  name        = "mfa-required"
  description = "Holders must present a second factor when signing in with a password. Granted through the platform-admins group."
}

resource "keycloak_role" "mfa_exempt" {
  realm_id    = keycloak_realm.homelab.id
  name        = "mfa-exempt"
  description = "Exempt from MFA once mfa_enforce_all is true. Break-glass and non-human accounts only."
}

locals {
  mfa_scope_role   = var.mfa_enforce_all ? keycloak_role.mfa_exempt.name : keycloak_role.mfa_required.name
  mfa_enforced_neg = var.mfa_enforce_all
}

resource "keycloak_authentication_flow" "browser_mfa" {
  realm_id = keycloak_realm.homelab.id
  alias    = "browser-mfa"
}

resource "keycloak_authentication_execution" "cookie" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_flow.browser_mfa.alias
  authenticator     = "auth-cookie"
  requirement       = "ALTERNATIVE"
}

resource "keycloak_authentication_execution" "idp_redirector" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_flow.browser_mfa.alias
  authenticator     = "identity-provider-redirector"
  requirement       = "ALTERNATIVE"
  depends_on        = [keycloak_authentication_execution.cookie]
}

resource "keycloak_authentication_subflow" "forms" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_flow.browser_mfa.alias
  alias             = "browser-mfa forms"
  provider_id       = "basic-flow"
  requirement       = "ALTERNATIVE"
  depends_on        = [keycloak_authentication_execution.idp_redirector]
}

resource "keycloak_authentication_execution" "username_password" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.forms.alias
  authenticator     = "auth-username-password-form"
  requirement       = "REQUIRED"
}

# Enforced second factor.
resource "keycloak_authentication_subflow" "mfa_enforced" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.forms.alias
  alias             = "browser-mfa enforced"
  provider_id       = "basic-flow"
  requirement       = "CONDITIONAL"
  depends_on        = [keycloak_authentication_execution.username_password]
}

resource "keycloak_authentication_execution" "mfa_enforced_role" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced.alias
  authenticator     = "conditional-user-role"
  requirement       = "REQUIRED"
}

resource "keycloak_authentication_execution_config" "mfa_enforced_role" {
  realm_id     = keycloak_realm.homelab.id
  execution_id = keycloak_authentication_execution.mfa_enforced_role.id
  alias        = "mfa-enforced-role"
  config = {
    condUserRole = local.mfa_scope_role
    negate       = tostring(local.mfa_enforced_neg)
  }
}

resource "keycloak_authentication_execution" "mfa_enforced_passkey" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced.alias
  authenticator     = "conditional-credential"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_role]
}

resource "keycloak_authentication_execution_config" "mfa_enforced_passkey" {
  realm_id     = keycloak_realm.homelab.id
  execution_id = keycloak_authentication_execution.mfa_enforced_passkey.id
  alias        = "mfa-enforced-credential"
  config       = { credentials = "webauthn-passwordless" }
}

# Second step 1: TOTP, for users who have one.
resource "keycloak_authentication_subflow" "mfa_enforced_totp" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced.alias
  alias             = "browser-mfa enforced totp"
  provider_id       = "basic-flow"
  requirement       = "CONDITIONAL"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_passkey]
}

resource "keycloak_authentication_execution" "mfa_enforced_totp_configured" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced_totp.alias
  authenticator     = "conditional-user-configured"
  requirement       = "REQUIRED"
}

resource "keycloak_authentication_execution" "mfa_enforced_totp_otp" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced_totp.alias
  authenticator     = "auth-otp-form"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_totp_configured]
}

# Second step 2: the passkey itself, for users who have one but no TOTP.
resource "keycloak_authentication_subflow" "mfa_enforced_passkey_step" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced.alias
  alias             = "browser-mfa enforced passkey"
  provider_id       = "basic-flow"
  requirement       = "CONDITIONAL"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_totp_otp]
}

resource "keycloak_authentication_execution" "mfa_enforced_passkey_step_configured" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced_passkey_step.alias
  authenticator     = "conditional-user-configured"
  requirement       = "REQUIRED"
}

resource "keycloak_authentication_execution" "mfa_enforced_passkey_step_no_totp" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced_passkey_step.alias
  authenticator     = "conditional-sub-flow-executed"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_passkey_step_configured]
}

resource "keycloak_authentication_execution_config" "mfa_enforced_passkey_step_no_totp" {
  realm_id     = keycloak_realm.homelab.id
  execution_id = keycloak_authentication_execution.mfa_enforced_passkey_step_no_totp.id
  alias        = "mfa-enforced-no-totp-step"
  config = {
    flow_to_check = keycloak_authentication_subflow.mfa_enforced_totp.alias
    check_result  = "not-executed"
  }
}

resource "keycloak_authentication_execution" "mfa_enforced_passkey_step_webauthn" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced_passkey_step.alias
  authenticator     = "webauthn-authenticator-passwordless"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_passkey_step_no_totp]
}

# Second step 3: enrollment, only for users who have neither factor. The
# REQUIRED OTP form is what triggers CONFIGURE_TOTP. It must not run for a user
# who holds a passkey, or the password alone could enroll a new authenticator.
resource "keycloak_authentication_subflow" "mfa_enforced_enroll" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced.alias
  alias             = "browser-mfa enforced enroll"
  provider_id       = "basic-flow"
  requirement       = "CONDITIONAL"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_passkey_step_webauthn]
}

resource "keycloak_authentication_execution" "mfa_enforced_enroll_no_totp" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced_enroll.alias
  authenticator     = "conditional-sub-flow-executed"
  requirement       = "REQUIRED"
}

resource "keycloak_authentication_execution_config" "mfa_enforced_enroll_no_totp" {
  realm_id     = keycloak_realm.homelab.id
  execution_id = keycloak_authentication_execution.mfa_enforced_enroll_no_totp.id
  alias        = "mfa-enforced-enroll-no-totp-step"
  config = {
    flow_to_check = keycloak_authentication_subflow.mfa_enforced_totp.alias
    check_result  = "not-executed"
  }
}

resource "keycloak_authentication_execution" "mfa_enforced_enroll_no_passkey" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced_enroll.alias
  authenticator     = "conditional-sub-flow-executed"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_enroll_no_totp]
}

resource "keycloak_authentication_execution_config" "mfa_enforced_enroll_no_passkey" {
  realm_id     = keycloak_realm.homelab.id
  execution_id = keycloak_authentication_execution.mfa_enforced_enroll_no_passkey.id
  alias        = "mfa-enforced-enroll-no-passkey-step"
  config = {
    flow_to_check = keycloak_authentication_subflow.mfa_enforced_passkey_step.alias
    check_result  = "not-executed"
  }
}

resource "keycloak_authentication_execution" "mfa_enforced_enroll_otp" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_enforced_enroll.alias
  authenticator     = "auth-otp-form"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_enroll_no_passkey]
}

# Voluntary second factor for everyone outside the enforced set: prompted only
# if they have enrolled one, as in Keycloak's stock browser flow.
resource "keycloak_authentication_subflow" "mfa_optional" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.forms.alias
  alias             = "browser-mfa optional"
  provider_id       = "basic-flow"
  requirement       = "CONDITIONAL"
  depends_on        = [keycloak_authentication_execution.mfa_enforced_enroll_otp]
}

resource "keycloak_authentication_execution" "mfa_optional_role" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_optional.alias
  authenticator     = "conditional-user-role"
  requirement       = "REQUIRED"
}

resource "keycloak_authentication_execution_config" "mfa_optional_role" {
  realm_id     = keycloak_realm.homelab.id
  execution_id = keycloak_authentication_execution.mfa_optional_role.id
  alias        = "mfa-optional-role"
  config = {
    condUserRole = local.mfa_scope_role
    negate       = tostring(!local.mfa_enforced_neg)
  }
}

resource "keycloak_authentication_execution" "mfa_optional_configured" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_optional.alias
  authenticator     = "conditional-user-configured"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.mfa_optional_role]
}

resource "keycloak_authentication_execution" "mfa_optional_passkey" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_optional.alias
  authenticator     = "conditional-credential"
  requirement       = "REQUIRED"
  depends_on        = [keycloak_authentication_execution.mfa_optional_configured]
}

resource "keycloak_authentication_execution_config" "mfa_optional_passkey" {
  realm_id     = keycloak_realm.homelab.id
  execution_id = keycloak_authentication_execution.mfa_optional_passkey.id
  alias        = "mfa-optional-credential"
  config       = { credentials = "webauthn-passwordless" }
}

resource "keycloak_authentication_execution" "mfa_optional_webauthn" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_optional.alias
  authenticator     = "webauthn-authenticator"
  requirement       = "ALTERNATIVE"
  depends_on        = [keycloak_authentication_execution.mfa_optional_passkey]
}

resource "keycloak_authentication_execution" "mfa_optional_otp" {
  realm_id          = keycloak_realm.homelab.id
  parent_flow_alias = keycloak_authentication_subflow.mfa_optional.alias
  authenticator     = "auth-otp-form"
  requirement       = "ALTERNATIVE"
  depends_on        = [keycloak_authentication_execution.mfa_optional_webauthn]
}

resource "keycloak_authentication_bindings" "homelab" {
  realm_id     = keycloak_realm.homelab.id
  browser_flow = keycloak_authentication_flow.browser_mfa.alias

  # Bind only once every execution and its config exists, and unbind first on destroy.
  depends_on = [
    keycloak_authentication_execution.mfa_optional_otp,
    keycloak_authentication_execution_config.mfa_enforced_role,
    keycloak_authentication_execution_config.mfa_enforced_passkey,
    keycloak_authentication_execution_config.mfa_enforced_passkey_step_no_totp,
    keycloak_authentication_execution_config.mfa_enforced_enroll_no_totp,
    keycloak_authentication_execution_config.mfa_enforced_enroll_no_passkey,
    keycloak_authentication_execution_config.mfa_optional_role,
    keycloak_authentication_execution_config.mfa_optional_passkey,
    keycloak_group_roles.platform_admins_immich_admin,
  ]
}
