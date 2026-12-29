#!/usr/bin/env bash
# `tofu fmt -check` over tofu/modules (tofu/live holds only .hcl, which fmt skips)
# and `tofu init -backend=false && tofu validate` for every tofu/modules/* unit.
#
# Each module is validated in a throwaway copy so no .terraform/ or lock file
# lands in the checkout. Terragrunt normally generates the decrypted-secrets
# locals (root.hcl's secrets_tf) into units that use them; the same text is
# extracted from root.hcl and dropped into the copy, so validation sees the
# real local names without the age key. `validate` never evaluates data
# sources, so the sops file is not read.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

tofu fmt -check -recursive -diff tofu/modules

secrets_tf="$(awk '
  /secrets_tf = <<-EOF/ { on = 1; next }
  on && /^[[:space:]]*EOF[[:space:]]*$/ { exit }
  on { print }
' tofu/live/root.hcl | sed 's|\${local.repo_root}|/nonexistent|')"
[ -n "$secrets_tf" ] || { echo "::error::could not extract secrets_tf from tofu/live/root.hcl"; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# core-addons reads the age key with file(pathexpand("~/.config/sops/age/keys.txt")),
# which validate evaluates. Point HOME at a throwaway dir holding a dummy key
# so the check passes the same with or without the real key present.
export HOME="$work/home"
mkdir -p "$HOME/.config/sops/age"
echo "not-a-real-key" >"$HOME/.config/sops/age/keys.txt"

fail=0
for module in tofu/modules/*/; do
  name="$(basename "$module")"
  cp -r "$module" "$work/$name"
  if grep -q 'carlpett/sops' "$work/$name"/*.tf; then
    printf '%s\n' "$secrets_tf" >"$work/$name/secrets.tf"
  fi
  echo "::group::tofu validate $name"
  if (cd "$work/$name" && tofu init -backend=false -input=false -no-color >/dev/null && tofu validate -no-color); then
    echo "ok: $name"
  else
    echo "::error title=tofu validate failed::tofu/modules/$name"
    fail=1
  fi
  echo "::endgroup::"
done
exit "$fail"
