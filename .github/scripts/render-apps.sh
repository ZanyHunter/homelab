#!/usr/bin/env bash
# Renders every apps/*/overlays/<env> (default: prod) into <outdir>/<app>.yaml.
#
# The ksops exec plugin and the age key are not available in CI, so each
# ksops generator is swapped, in a throwaway copy of apps/, for the still
# encrypted *.enc.yaml files it lists (minus their `sops:` metadata). sops
# only encrypts leaf values under data/stringData/email, so the Secrets keep
# their real kind, name and namespace and render with ENC[...] placeholder
# values; the real files in the checkout are never modified.
#
# Fails if an overlay does not build or if any __TOKEN__ placeholder is left
# in the rendered output (an overlay `replacements:` block that missed it).
set -euo pipefail

env_name="${1:-prod}"
outdir="${2:-rendered}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp -r "$repo_root/apps" "$work/apps"
mkdir -p "$outdir"

while IFS= read -r gen; do
  dir="$(dirname "$gen")"
  case "$dir" in */overlays/*) [ "$(basename "$dir")" = "$env_name" ] || continue ;; esac
  rel="${dir#"$work"/}"
  echo "ksops: replacing generator in $rel with its encrypted files (values stay ENC[...])"
  while IFS= read -r f; do
    yq -i 'del(.sops)' "$dir/$f"
    F="$f" yq -i '.resources += [strenv(F)]' "$dir/kustomization.yaml"
  done < <(yq '.files[]' "$gen")
  yq -i '.generators -= ["ksops-generator.yaml"] | select(.generators | length > 0) // del(.generators)' "$dir/kustomization.yaml"
  rm "$gen"
done < <(find "$work/apps" -name ksops-generator.yaml | sort)

fail=0
for overlay in "$work"/apps/*/overlays/"$env_name"; do
  [ -d "$overlay" ] || continue
  app="$(basename "$(dirname "$(dirname "$overlay")")")"
  if ! kubectl kustomize "$overlay" >"$outdir/$app.yaml" 2>"$outdir/$app.err"; then
    echo "::error title=kustomize build failed::apps/$app/overlays/$env_name"
    cat "$outdir/$app.err"
    fail=1
    continue
  fi
  rm "$outdir/$app.err"
  if leftover="$(grep -nE '__[A-Z0-9_]+__' "$outdir/$app.yaml")"; then
    echo "::error title=Unreplaced placeholder token::apps/$app/overlays/$env_name"
    echo "$leftover"
    fail=1
    continue
  fi
  echo "rendered apps/$app/overlays/$env_name ($(grep -c '^kind:' "$outdir/$app.yaml") objects)"
done
exit "$fail"
