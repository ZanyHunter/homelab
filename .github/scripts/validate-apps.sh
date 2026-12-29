#!/usr/bin/env bash
# Renders apps/*/overlays/prod (render-apps.sh) and validates the output with
# kubeconform: built-in kinds against the Kubernetes schemas matching the
# pinned kubectl, CRDs against the datreeio CRDs-catalog.
#
# There is no -ignore-missing-schemas: an object kind with no schema fails the
# run, so a new CRD forces a deliberate decision. The kinds skipped below are
# the only exceptions:
#   CustomResourceDefinition      no schema in either source
#   TalosUpgrade/KubernetesUpgrade  the catalog's tuppr schema predates the
#                                   fields apps/tuppr uses (maintenance,
#                                   silences, waitForVolumeDetach)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="${RENDER_DIR:-$(mktemp -d)}"
cache="${KUBECONFORM_CACHE:-$(mktemp -d)}"
k8s_version="$(kubectl version --client -o json | yq '.clientVersion.gitVersion | sub("^v"; "")')"

"$here/render-apps.sh" prod "$out"

kubeconform \
  -kubernetes-version "$k8s_version" \
  -strict -summary \
  -cache "$cache" \
  -schema-location default \
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
  -skip CustomResourceDefinition,TalosUpgrade,KubernetesUpgrade \
  "$out"/*.yaml
