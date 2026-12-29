#!/usr/bin/env bash
# Restore drill: proves the daily Velero File System Backups restore into a
# throwaway drill-<app> namespace and that the data in them is usable.
# See docs/src/guides/restore-drill.md before running with --execute.
set -euo pipefail

PROG=${0##*/}
CTX=${DRILL_CONTEXT:-admin@prod}
VNS=${DRILL_VELERO_NAMESPACE:-velero}
RESTORE_TIMEOUT=${DRILL_RESTORE_TIMEOUT:-5400}
POD_TIMEOUT=${DRILL_POD_TIMEOUT:-1800}
CLEANUP_TIMEOUT=${DRILL_CLEANUP_TIMEOUT:-1800}
CHECK_IMAGE=${DRILL_CHECK_IMAGE:-docker.io/library/python:3.13-alpine}
HOLD_IMAGE=${DRILL_HOLD_IMAGE:-registry.k8s.io/pause:3.10}
DIAG_DIR=${DRILL_DIAG_DIR:-./restore-drill-logs}
FILE_TOLERANCE_PCT=${DRILL_FILE_TOLERANCE_PCT:-10}
ROW_TOLERANCE_PCT=${DRILL_ROW_TOLERANCE_PCT:-25}
PG_DATA_DIR=/var/lib/postgresql/data
ANNOTATION=backup.velero.io/backup-volumes
HOLD_NAME=homelab-drill-hold
BLOCKED_SCHEDULER=homelab-drill-blocked
SKIP_NAMESPACES=" velero garage kube-system kube-public kube-node-lease default argocd "

EXECUTE=0
ASSUME_YES=0
ALL=0
CLEANUP_ONLY=0
PIN_BACKUP=""
APPS=()

RUN_ID=$(date -u +%y%m%d%H%M%S)
WORK=$(mktemp -d)
RESULTS="$WORK/results.tsv"
: >"$RESULTS"
CLEANUP_FAILED=0
TRACK_APPS=()

usage() {
  cat <<EOF
Usage: $PROG (--app <namespace> [--app ...] | --all) [--execute [--yes]] [--backup <name>]
       $PROG --cleanup [--execute]

Restores the newest Completed Velero backup of each app namespace into
drill-<namespace>, verifies the restored data, prints a PASS/WARN/FAIL table and
removes everything it created.

  --app <ns>     drill one namespace (repeatable); must hold an annotated pod
  --all          drill every namespace with a $ANNOTATION pod, one at a time
  --dry-run      print the plan only; read-only kubectl calls (default)
  --execute      actually create the drill namespaces and Velero restores
  --yes          skip the interactive confirmation of --execute
  --backup <b>   restore this backup instead of the newest suitable one
  --cleanup      remove leftovers of an interrupted drill (everything labelled
                 homelab.drill=true); prints what it would delete unless --execute

Environment: DRILL_CONTEXT (default admin@prod), DRILL_RESTORE_TIMEOUT (s),
DRILL_POD_TIMEOUT (s), DRILL_CLEANUP_TIMEOUT (s), DRILL_CHECK_IMAGE,
DRILL_HOLD_IMAGE, DRILL_FILE_TOLERANCE_PCT, DRILL_ROW_TOLERANCE_PCT,
DRILL_DIAG_DIR (default ./restore-drill-logs: restore describe/logs and drill
namespace state are saved there before cleanup).
EOF
}

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 2; }
k() { kubectl --context "$CTX" "$@"; }
v() { velero --kubecontext "$CTX" --namespace "$VNS" "$@"; }

record() { # app volume kind status detail
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" >>"$RESULTS"
}

# ---------------------------------------------------------------- arguments

while (($#)); do
  case $1 in
    --app) [[ $# -ge 2 ]] || die "--app needs a namespace"; APPS+=("$2"); shift 2 ;;
    --all) ALL=1; shift ;;
    --dry-run) EXECUTE=0; shift ;;
    --execute) EXECUTE=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --backup) [[ $# -ge 2 ]] || die "--backup needs a name"; PIN_BACKUP=$2; shift 2 ;;
    --cleanup) CLEANUP_ONLY=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

if ((CLEANUP_ONLY)); then
  ((ALL == 0 && ${#APPS[@]} == 0)) || die "--cleanup takes no --app/--all"
else
  ((ALL == 1 && ${#APPS[@]} > 0)) && die "use --all or --app, not both"
  ((ALL == 1 || ${#APPS[@]} > 0)) || { usage >&2; die "need --app <namespace> or --all"; }
fi
[[ -z $PIN_BACKUP || $ALL == 0 ]] || die "--backup only makes sense with a single --app"

# ------------------------------------------------------------------- guards

guard_cluster() {
  local current phase
  current=$(kubectl config current-context 2>/dev/null) || die "no current kubectl context"
  [[ $current == "$CTX" ]] || die "kubectl context is '$current', expected '$CTX' (the prod cluster): refusing"
  k get storageclass ceph-rbd-prod >/dev/null 2>&1 || die "StorageClass ceph-rbd-prod not found: this is not the prod cluster"
  phase=$(k -n "$VNS" get backupstoragelocations.velero.io default -o jsonpath='{.status.phase}' 2>/dev/null) || die "cannot read the Velero BackupStorageLocation"
  [[ $phase == Available ]] || die "Velero BackupStorageLocation 'default' is '$phase', not Available (Garage may be stalled): not starting"
}

guard_drill_ns() { # name
  [[ $1 =~ ^drill-[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "internal: '$1' is not a drill-* namespace name"
}

is_drill_labelled() { # kind name [namespace]
  local nsarg=()
  [[ -n ${3:-} ]] && nsarg=(-n "$3")
  k get "$1" "$2" "${nsarg[@]}" -o json 2>/dev/null | jq -e '.metadata.labels["homelab.drill"] == "true"' >/dev/null 2>&1
}

# ------------------------------------------------------------ cluster state

load_state() {
  log "reading cluster state (read-only)"
  k get pods -A -o json >"$WORK/pods-all.json"
  k get pv -o json >"$WORK/pv.json"
  k get storageclass -o json >"$WORK/sc.json"
  k -n "$VNS" get backups.velero.io -o json >"$WORK/backups.json"
  k -n "$VNS" get podvolumebackups.velero.io -o json >"$WORK/pvb.json"
  SCRATCH_SC=$(jq -r '[.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true" and .provisioner == "nfs.csi.k8s.io") | .metadata.name][0] // ""' "$WORK/sc.json")
  AVAILABLE_PVS=$(jq -r '[.items[] | select(.status.phase == "Available" and (.spec.storageClassName // "") == "") | .metadata.name] | join(" ")' "$WORK/pv.json")
}

discover_apps() {
  jq -r --arg a "$ANNOTATION" '[.items[] | select(.metadata.annotations[$a] != null) | .metadata.namespace] | unique[]' "$WORK/pods-all.json"
}

# ----------------------------------------------------------------- planning

choose_backup() { # ns pin
  jq -c --arg ns "$1" --arg pin "$2" --slurpfile pvb "$WORK/pvb.json" '
    def needed: ["pods","persistentvolumeclaims","persistentvolumes","secrets","configmaps","services","serviceaccounts","deployments.apps","statefulsets.apps","replicasets.apps"];
    def starved($b): ((($b.spec.excludedResources // []) + ($b.spec.excludedNamespaceScopedResources // [])) | map(select(. as $r | needed | index($r) != null)) | length) > 0;
    def covers($b): ((($b.spec.includedNamespaces // ["*"]) | (index("*") != null or index($ns) != null))
                     and (($b.spec.excludedNamespaces // []) | index($ns)) == null);
    ($pvb[0].items | map(select(.spec.pod.namespace == $ns))
       | group_by(.metadata.labels["velero.io/backup-name"])
       | map({key: .[0].metadata.labels["velero.io/backup-name"], value: .}) | from_entries) as $by
    | [ .items[]
        | select(.status.phase == "Completed" and (.status.errors // 0) == 0)
        | select($pin == "" or .metadata.name == $pin)
        | . as $b
        | select(covers($b) and (starved($b) | not))
        | ($by[$b.metadata.name] // []) as $p
        | select(($p | length) > 0 and ($p | all(.status.phase == "Completed")))
        | {name: $b.metadata.name, created: $b.metadata.creationTimestamp, warnings: ($b.status.warnings // 0),
           pvbs: ($p | map({volume: .spec.volume, pod: .spec.pod.name, pvcUid: (.metadata.labels["velero.io/pvc-uid"] // ""),
                            bytes: (.status.progress.totalBytes // 0)}))} ]
    | sort_by(.created) | last // empty' "$WORK/backups.json"
}

# build_plan <ns>: fills $WORK/<ns>/* and issues.txt (reasons to refuse) / warns.txt
build_plan() {
  local ns=$1 f="$WORK/$1" bk
  mkdir -p "$f"
  : >"$f/issues.txt"
  : >"$f/warns.txt"
  PLAN_OK=0

  jq --arg ns "$ns" '[.items[] | select(.metadata.namespace == $ns)]' "$WORK/pods-all.json" >"$f/pods.json"
  k -n "$ns" get pvc -o json >"$f/pvc.json"
  k -n "$ns" get deployments,statefulsets -o json >"$f/workloads.json"
  k -n "$ns" get services -o json >"$f/svc.json"
  k get namespace "$ns" -o json >"$f/ns.json"

  [[ "$SKIP_NAMESPACES" != *" $ns "* ]] || echo "namespace $ns is never drilled" >>"$f/issues.txt"
  [[ $ns != drill-* ]] || echo "namespace $ns is itself a drill namespace" >>"$f/issues.txt"
  ((${#ns} <= 44)) || echo "namespace name too long for drill-<ns>-<run> restore name" >>"$f/issues.txt"
  if k get namespace "drill-$ns" >/dev/null 2>&1; then
    echo "namespace drill-$ns already exists (leftover? run --cleanup)" >>"$f/issues.txt"
  fi

  # annotated volumes of running pods
  jq --arg a "$ANNOTATION" --arg pg "$PG_DATA_DIR" '
    [.[] | select(.status.phase == "Running" and .metadata.annotations[$a] != null) | . as $p
     | ($p.metadata.annotations[$a] | split(",") | map(gsub("^\\s+|\\s+$"; "")) | .[]) as $vol
     | ($p.spec.volumes[] | select(.name == $vol and .persistentVolumeClaim != null)) as $v
     | ([$p.spec.containers[] | . as $c | ($c.volumeMounts // [])[] | select(.name == $vol)
         | {container: $c.name, mount: .mountPath,
            uid: ($c.securityContext.runAsUser // $p.spec.securityContext.runAsUser),
            gid: ($c.securityContext.runAsGroup // $p.spec.securityContext.runAsGroup)}] | .[0]) as $m
     | {pod: $p.metadata.name, app: ($p.metadata.labels.app // ""), volume: $vol, claim: $v.persistentVolumeClaim.claimName,
        container: ($m.container // ""), mount: ($m.mount // ""), uid: $m.uid, gid: $m.gid,
        fsGroup: $p.spec.securityContext.fsGroup,
        kind: (if $m.mount == $pg then "postgres" else "files" end)}]' "$f/pods.json" >"$f/vols0.json"

  if [[ $(jq length "$f/vols0.json") == 0 ]]; then
    echo "no running pod in $ns carries $ANNOTATION" >>"$f/issues.txt"
  fi
  if [[ $(jq '[.[] | select(.app == "" or .container == "")] | length' "$f/vols0.json") != 0 ]]; then
    echo "an annotated pod has no 'app' label or its volume is not mounted: cannot hold its sibling pods safely" >>"$f/issues.txt"
  fi

  # PVC <-> PV classification (static PVs have no provisioned-by annotation)
  jq -n --slurpfile pvc "$f/pvc.json" --slurpfile pv "$WORK/pv.json" '
    [$pvc[0].items[] | . as $c
     | ($pv[0].items[] | select(.metadata.name == $c.spec.volumeName)) as $v
     | {name: $c.metadata.name, uid: $c.metadata.uid, size: $c.spec.resources.requests.storage,
        sc: ($c.spec.storageClassName // ""), access: $c.spec.accessModes,
        dynamic: ($v.metadata.annotations["pv.kubernetes.io/provisioned-by"] != null),
        backing: (if $v.spec.nfs != null then "nfs://" + $v.spec.nfs.server + $v.spec.nfs.path else ($v.spec.csi.driver // "other") end)}]' >"$f/pvcs.json"
  jq '[.[] | select(.dynamic | not)]' "$f/pvcs.json" >"$f/static.json"

  if [[ $(jq length "$f/static.json") != 0 && -z $SCRATCH_SC ]]; then
    echo "static PVC present but no default nfs.csi.k8s.io StorageClass to swap it for" >>"$f/issues.txt"
  fi
  if [[ -n $AVAILABLE_PVS ]]; then
    echo "Available PVs with an empty class exist ($AVAILABLE_PVS): a drill PVC could claim one" >>"$f/issues.txt"
  fi
  local lb
  lb=$(jq -r '[.items[] | select(.spec.type == "LoadBalancer") | .metadata.name] | join(",")' "$f/svc.json")
  [[ -z $lb ]] || echo "LoadBalancer Services in $ns ($lb): a restored copy could claim a live MetalLB address" >>"$f/issues.txt"

  # volumes enriched with PVC uid/size/class and the backup's PVB bytes
  bk=$(choose_backup "$ns" "$PIN_BACKUP" || true)
  if [[ -z $bk ]]; then
    echo "no Completed backup with all-Completed PodVolumeBackups for $ns${PIN_BACKUP:+ named $PIN_BACKUP}" >>"$f/issues.txt"
    bk='{"name":"","created":"","warnings":0,"pvbs":[]}'
  fi
  echo "$bk" >"$f/backup.json"

  jq -n --slurpfile vols "$f/vols0.json" --slurpfile pvc "$f/pvcs.json" --slurpfile bk "$f/backup.json" '
    $vols[0] | map(. as $v | ($pvc[0][] | select(.name == $v.claim)) as $c
      | ($bk[0].pvbs | map(select(.pvcUid == $c.uid))) as $m
      | $v + {pvcUid: $c.uid, size: $c.size, sc: $c.sc, dynamic: $c.dynamic,
              inBackup: (($m | length) > 0), expectedBytes: ($m | map(.bytes) | add // 0)})' >"$f/vols.json"

  local nv
  nv=$(jq length "$f/vols0.json")
  if [[ $(jq length "$f/vols.json") != "$nv" ]]; then
    echo "an annotated volume's PVC could not be matched to a bound PV" >>"$f/issues.txt"
  fi
  if [[ $(jq '[.[] | select(.dynamic | not)] | length' "$f/vols.json") != 0 ]]; then
    echo "an annotated volume sits on a static PV" >>"$f/issues.txt"
  fi
  if [[ $(jq '[.[] | select(.inBackup | not)] | length' "$f/vols.json") != 0 ]]; then
    echo "chosen backup has no PodVolumeBackup for $(jq -r '[.[] | select(.inBackup | not) | .claim] | join(",")' "$f/vols.json")" >>"$f/issues.txt"
  fi
  if [[ $(jq '[.[] | select(.kind == "files" and (.uid == null))] | length' "$f/vols.json") != 0 ]]; then
    echo "checker pod will run as uid 65534 for a volume whose app pod has no explicit runAsUser (may be unreadable)" >>"$f/warns.txt"
  fi
  if [[ $(jq '[.[] | select(any(.metadata.ownerReferences[]?; .kind == "Job"))] | length' "$f/pods.json") != 0 ]]; then
    echo "pods owned by Jobs exist in $ns; completed ones are skipped by Velero, a Running one would be restored held" >>"$f/warns.txt"
  fi

  build_rules "$ns"
  [[ -s "$f/issues.txt" ]] || PLAN_OK=1
}

build_rules() { # ns
  local ns=$1 f="$WORK/$1" pg hold dyn
  pg=$(jq -c '[.[] | select(.kind == "postgres") | .app] | unique' "$f/vols.json")
  hold=$(jq -c '[.[] | select(.kind != "postgres") | .app] | unique' "$f/vols.json")
  dyn=$(jq -c '[.[] | select(.dynamic) | .name]' "$f/pvcs.json")
  jq -n --arg ns "$ns" --argjson pg "$pg" --argjson hold "$hold" --argjson dyn "$dyn" \
    --slurpfile st "$f/static.json" --arg scratch "$SCRATCH_SC" \
    --arg holdName "$HOLD_NAME" --arg holdImage "$HOLD_IMAGE" --arg blocked "$BLOCKED_SCHEDULER" '
    def rx($names): "^(" + ($names | map(gsub("\\."; "\\.")) | join("|")) + ")$";
    def nsc($gr): {namespaces: [$ns], groupResource: $gr};
    [ {conditions: nsc("**"),
       mergePatches: [{patchData: ({metadata: {labels: {"argocd.argoproj.io/instance": null},
                                               annotations: {"argocd.argoproj.io/tracking-id": null}}} | tojson)}]},
      {conditions: (nsc("pods") + {labelSelector: {matchExpressions: [{key: "app", operator: "NotIn", values: ($pg + $hold)}]}}),
       patches: [{operation: "replace", path: "/spec/schedulerName", value: $blocked}]} ]
    + (if ($hold | length) > 0 then
        [{conditions: (nsc("pods") + {labelSelector: {matchExpressions: [{key: "app", operator: "In", values: $hold}]}}),
          patches: [{operation: "add", path: "/spec/initContainers/1",
                     value: ({name: $holdName, image: $holdImage, imagePullPolicy: "IfNotPresent",
                              securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]},
                                                readOnlyRootFilesystem: true, runAsNonRoot: true, runAsUser: 65532,
                                                runAsGroup: 65532, seccompProfile: {type: "RuntimeDefault"}},
                              resources: {requests: {cpu: "1m", memory: "4Mi"}, limits: {memory: "16Mi"}}} | tojson)}]}]
       else [] end)
    + (if ($dyn | length) > 0 then
        [{conditions: (nsc("persistentvolumeclaims") + {resourceNameRegex: rx($dyn)}),
          patches: [{operation: "remove", path: "/spec/volumeName"}]}]
       else [] end)
    + [ $st[0][] | {conditions: (nsc("persistentvolumeclaims") + {resourceNameRegex: rx([.name])}),
                    patches: [{operation: "remove", path: "/spec/volumeName"},
                              {operation: "add", path: "/spec/storageClassName", value: $scratch},
                              {operation: "replace", path: "/spec/resources/requests/storage", value: "1Gi"}]} ]
    | {version: "v1", resourceModifierRules: .}' >"$f/rules.json"
}

# --------------------------------------------------------------- dry-run view

restore_name() { printf 'drill-%s-%s' "$1" "$RUN_ID"; }

INCLUDE_RESOURCES=(persistentvolumeclaims persistentvolumes statefulsets.apps deployments.apps replicasets.apps pods configmaps secrets services serviceaccounts roles.rbac.authorization.k8s.io rolebindings.rbac.authorization.k8s.io)
EXCLUDE_RESOURCES=(ingresses.networking.k8s.io certificates.cert-manager.io certificaterequests.cert-manager.io orders.acme.cert-manager.io challenges.acme.cert-manager.io externalsecrets.external-secrets.io networkpolicies.networking.k8s.io cronjobs.batch jobs.batch daemonsets.apps)

join_csv() { local IFS=,; printf '%s' "$*"; }

# Renders the Restore client-side (-o json does not create it) and refuses to go on unless the
# resource filters that keep the drill off live state are all in the spec.
assert_restore_spec() { # ns; reads restore_args
  local ns=$1 spec
  mapfile -t args < <(restore_args "$ns")
  spec=$(v "${args[@]}" -o json) || return 1
  jq -e --argjson inc "$(printf '%s\n' "${INCLUDE_RESOURCES[@]}" | jq -R . | jq -s .)" \
    --argjson exc "$(printf '%s\n' "${EXCLUDE_RESOURCES[@]}" | jq -R . | jq -s .)" \
    --arg map "$ns:drill-$ns" '
    (.spec.includedResources // []) as $i | (.spec.excludedResources // []) as $e |
    ($inc - $i | length == 0) and ($exc - $e | length == 0) and
    (.spec.includeClusterResources == false) and
    ((.spec.namespaceMapping // {}) | to_entries | map("\(.key):\(.value)") == [$map])' >/dev/null <<<"$spec"
}

restore_args() { # ns -> one argument per line
  local ns=$1 f="$WORK/$1"
  printf '%s\n' restore create "$(restore_name "$ns")" \
    --from-backup "$(jq -r .name "$f/backup.json")" \
    --include-namespaces "$ns" \
    --namespace-mappings "$ns:drill-$ns"
  # velero keeps only the last of a repeated --include-resources/--exclude-resources flag, so each list is one comma-separated value.
  printf '%s\n' --include-resources "$(join_csv "${INCLUDE_RESOURCES[@]}")" \
    --exclude-resources "$(join_csv "${EXCLUDE_RESOURCES[@]}")"
  printf '%s\n' --include-cluster-resources=false \
    --preserve-nodeports=false \
    --resource-modifier-configmap "homelab-drill-$ns-$RUN_ID" \
    --labels "homelab.drill=true,homelab.drill/run=$RUN_ID"
}

print_plan() { # ns
  local ns=$1 f="$WORK/$1" dns="drill-$1" bk age
  bk=$(jq -r .name "$f/backup.json")
  echo "== app: $ns"
  if [[ -n $bk ]]; then
    age=$(jq -r '((now - (.created | fromdateiso8601)) / 3600 | floor | tostring) + "h"' "$f/backup.json")
    echo "   backup:    $bk (created $(jq -r .created "$f/backup.json"), ${age} old, $(jq '.pvbs | length' "$f/backup.json") PodVolumeBackups all Completed)"
  else
    echo "   backup:    NONE"
  fi
  echo "   restore:   $(restore_name "$ns")  $ns -> $dns  (no PVs, no Ingress/Certificate/ExternalSecret/NetworkPolicy/Job/DaemonSet, no cluster-scoped objects)"
  echo "   volumes:"
  jq -r '.[] | "     - \(.claim) [\(.sc) \(.size)] pod=\(.pod) app=\(.app) mount=\(.mount) kind=\(.kind) expected=\(.expectedBytes)B"' "$f/vols.json"
  local pg hold
  pg=$(jq -r '[.[] | select(.kind == "postgres") | .app] | unique | join(",")' "$f/vols.json")
  hold=$(jq -r '[.[] | select(.kind != "postgres") | .app] | unique | join(",")' "$f/vols.json")
  if [[ -n $pg ]]; then
    echo "   runs:      pods labelled app in [$pg] only (Postgres: Ready, per-table row counts compared with live)"
  else
    echo "   runs:      nothing (no Postgres volume in this app)"
  fi
  echo "   held:      pods labelled app in [${hold:-none}] get an init container '$HOLD_NAME' (image $HOLD_IMAGE) after Velero's restore-wait, so data restores but the app never starts; every other pod gets schedulerName=$BLOCKED_SCHEDULER"
  echo "   guard:     ValidatingAdmissionPolicy homelab-drill-$ns-$RUN_ID denies any Pod CREATE in $dns that is neither app=[${pg:-none}], nor carries '$HOLD_NAME', nor $BLOCKED_SCHEDULER, nor a drill checker"
  if [[ $(jq length "$f/static.json") != 0 ]]; then
    echo "   neutralised static PVCs (live NFS PV never restored, PVC swapped for an empty 1Gi $SCRATCH_SC volume):"
    jq -r '.[] | "     - \(.name) -> \(.backing) (\(.size) \(.access | join(",")))"' "$f/static.json"
  fi
  if [[ ${DRILL_VERBOSE:-0} == 1 ]]; then
    jq -c '.resourceModifierRules[]' "$f/rules.json" | sed 's/^/   rule:      /'
  fi
  local cmd
  mapfile -t cmd < <(restore_args "$ns")
  echo "   command:   velero --kubecontext $CTX -n $VNS $(printf '%q ' "${cmd[@]}")" | sed 's/ $//'
  echo "   modifiers: ConfigMap homelab-drill-$ns-$RUN_ID in $VNS, $(jq '.resourceModifierRules | length' "$f/rules.json") rules (DRILL_VERBOSE=1 prints them)"
  echo "   verify:    PVRs == PodVolumeBackups; Postgres pod Ready then per-table row counts vs live (±${ROW_TOLERANCE_PCT}%);"
  echo "              file volumes via a read-only checker pod: bytes vs backup (±${FILE_TOLERANCE_PCT}%), SQLite PRAGMA integrity_check"
  echo "   cleanup:   delete Restore, namespace $dns (label homelab.drill=true), VAP, modifier ConfigMap; wait for the Ceph PVs to vanish"
  if [[ -s "$f/warns.txt" ]]; then sed 's/^/   WARN:      /' "$f/warns.txt"; fi
  if [[ -s "$f/issues.txt" ]]; then sed 's/^/   REFUSED:   /' "$f/issues.txt"; else echo "   status:    ready to execute"; fi
  local ceph
  ceph=$(jq -r '[.[] | select(.sc | startswith("ceph-rbd")) | .size] | join("+")' "$f/vols.json")
  echo "   cost:      Ceph RBD volumes created for the duration of the drill: ${ceph:-none} (thin provisioned; every other PVC in $ns is recreated empty too)"
}

# ------------------------------------------------------------------- execute

policy_json() { # ns
  local ns=$1 f="$WORK/$1" dns="drill-$1" name="homelab-drill-$1-$RUN_ID" pg expr
  pg=$(jq -c '[.[] | select(.kind == "postgres") | .app] | unique' "$f/vols.json")
  expr="(has(object.metadata.labels) && 'app' in object.metadata.labels && object.metadata.labels['app'] in $pg)"
  expr+=" || (has(object.spec.initContainers) && object.spec.initContainers.exists(c, c.name == '$HOLD_NAME'))"
  expr+=" || object.spec.schedulerName == '$BLOCKED_SCHEDULER'"
  expr+=" || (has(object.metadata.labels) && 'homelab.drill' in object.metadata.labels && object.metadata.labels['homelab.drill'] == 'true')"
  jq -n --arg name "$name" --arg dns "$dns" --arg run "$RUN_ID" --arg expr "$expr" '
    {apiVersion: "v1", kind: "List", items: [
      {apiVersion: "admissionregistration.k8s.io/v1", kind: "ValidatingAdmissionPolicy",
       metadata: {name: $name, labels: {"homelab.drill": "true", "homelab.drill/run": $run}},
       spec: {failurePolicy: "Fail",
              matchConstraints: {resourceRules: [{apiGroups: [""], apiVersions: ["v1"], operations: ["CREATE"], resources: ["pods"]}]},
              validations: [{expression: $expr, message: "homelab-drill: this pod is not permitted in a drill namespace"}]}},
      {apiVersion: "admissionregistration.k8s.io/v1", kind: "ValidatingAdmissionPolicyBinding",
       metadata: {name: $name, labels: {"homelab.drill": "true", "homelab.drill/run": $run}},
       spec: {policyName: $name, validationActions: ["Deny"],
              matchResources: {namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": $dns, "homelab.drill": "true"}}}}}]}'
}

canary_pod() { # dns labelled(0/1)
  jq -n --arg dns "$1" --arg lab "$2" --arg image "$HOLD_IMAGE" '
    {apiVersion: "v1", kind: "Pod",
     metadata: ({name: "drill-canary", namespace: $dns} + (if $lab == "1" then {labels: {"homelab.drill": "true"}} else {} end)),
     spec: {automountServiceAccountToken: false,
            securityContext: {runAsNonRoot: true, runAsUser: 65532, seccompProfile: {type: "RuntimeDefault"}},
            containers: [{name: "c", image: $image,
                          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}, readOnlyRootFilesystem: true}}]}}'
}

create_namespace() { # ns
  local ns=$1 f="$WORK/$1" dns="drill-$1"
  guard_drill_ns "$dns"
  jq --arg dns "$dns" --arg run "$RUN_ID" '
    {apiVersion: "v1", kind: "Namespace",
     metadata: {name: $dns,
                labels: ((.metadata.labels // {}) | with_entries(select(.key | startswith("pod-security.kubernetes.io/")))
                         + {"homelab.drill": "true", "homelab.drill/run": $run})}}' "$f/ns.json" | k create -f - >/dev/null
}

wait_restore() { # name
  local name=$1 deadline=$((SECONDS + RESTORE_TIMEOUT)) phase=""
  while ((SECONDS < deadline)); do
    phase=$(k -n "$VNS" get restores.velero.io "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    case $phase in
      Completed | PartiallyFailed | Failed | FailedValidation) echo "$phase"; return 0 ;;
    esac
    sleep 15
  done
  echo "Timeout(${phase:-none})"
  return 1
}

wait_pod_ready() { # dns pod timeout
  local deadline=$((SECONDS + $3))
  while ((SECONDS < deadline)); do
    if k -n "$1" get pod "$2" -o json 2>/dev/null | jq -e '.status.conditions // [] | any(.type == "Ready" and .status == "True")' >/dev/null; then
      return 0
    fi
    sleep 10
  done
  return 1
}

verify_postgres() { # ns dns idx
  local ns=$1 dns=$2 f="$WORK/$1" i=$3 pod container claim sql live drill out
  pod=$(jq -r ".[$i].pod" "$f/vols.json")
  container=$(jq -r ".[$i].container" "$f/vols.json")
  claim=$(jq -r ".[$i].claim" "$f/vols.json")
  if ! wait_pod_ready "$dns" "$pod" "$POD_TIMEOUT"; then
    record "$ns" "$claim" postgres FAIL "pod $pod not Ready within ${POD_TIMEOUT}s"
    return 0
  fi
  sql="select table_schema||'.'||table_name||'|'||(xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text from information_schema.tables where table_type='BASE TABLE' and table_schema not in ('pg_catalog','information_schema') order by 1"
  # shellcheck disable=SC2016  # expanded by the container's shell, not ours
  local run='psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atq -c "$0"'
  drill="$f/pg-drill-$i.txt"
  live="$f/pg-live-$i.txt"
  if ! k -n "$dns" exec "$pod" -c "$container" -- sh -c "$run" "$sql" >"$drill" 2>"$f/pg-drill-$i.err"; then
    record "$ns" "$claim" postgres FAIL "psql in drilled pod failed: $(tr '\n' ' ' <"$f/pg-drill-$i.err" | cut -c1-160)"
    return 0
  fi
  if [[ ! -s $drill ]]; then
    record "$ns" "$claim" postgres FAIL "restored database has no tables"
    return 0
  fi
  # shellcheck disable=SC2016
  local runlive='PGOPTIONS="-c default_transaction_read_only=on" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atq -c "$0"'
  if ! k -n "$ns" exec "$pod" -c "$container" -- sh -c "$runlive" "$sql" >"$live" 2>"$f/pg-live-$i.err"; then
    record "$ns" "$claim" postgres WARN "restored $(wc -l <"$drill") tables, live comparison unavailable"
    return 0
  fi
  out=$(awk -F'|' -v tol="$ROW_TOLERANCE_PCT" '
    NR == FNR { live[$1] = $2; next }
    { drill[$1] = $2 }
    END {
      for (t in live) {
        if (!(t in drill)) { missing = missing " " t; fail = 1; continue }
        n++; l = live[t] + 0; d = drill[t] + 0; tl += l; td += d
        if (l > 0 && d == 0) { empty = empty " " t; warn = 1; continue }
        diff = (d > l) ? d - l : l - d; allow = l * tol / 100; if (allow < 20) allow = 20
        if (diff > allow) { drift = drift " " t "(" d "/" l ")"; warn = 1 }
      }
      if (tl > 0 && td < tl * (100 - tol) / 100) { shrunk = 1; fail = 1 }
      s = "PASS"; if (warn) s = "WARN"; if (fail) s = "FAIL"
      msg = n " tables, rows drill/live " td "/" tl
      if (missing != "") msg = msg "; missing:" missing
      if (shrunk) msg = msg "; total rows more than " tol "% below live"
      if (empty != "") msg = msg "; empty (live has rows):" empty
      if (drift != "") msg = msg "; drift>" tol "%:" drift
      if (n == 0) { s = "WARN"; msg = "live database has no tables to compare" }
      print s "\t" msg
    }' "$live" "$drill")
  record "$ns" "$claim" postgres "${out%%$'\t'*}" "${out#*$'\t'}"
}

CHECK_SCRIPT='
import json, os, sqlite3, stat, urllib.parse
out = {"files": 0, "bytes": 0, "unreadable": 0, "newest": 0, "sqlite": []}
for root, dirs, files in os.walk("/v", onerror=lambda e: out.__setitem__("unreadable", out["unreadable"] + 1)):
    dirs[:] = [d for d in dirs if d != "lost+found"]
    for name in files:
        p = os.path.join(root, name)
        try:
            st = os.lstat(p)
        except OSError:
            out["unreadable"] += 1
            continue
        if not stat.S_ISREG(st.st_mode):
            continue
        out["files"] += 1
        out["bytes"] += st.st_size
        out["newest"] = max(out["newest"], int(st.st_mtime))
        if st.st_size < 100:
            continue
        try:
            with open(p, "rb") as fh:
                head = fh.read(16)
        except OSError:
            out["unreadable"] += 1
            continue
        if head == b"SQLite format 3\x00":
            try:
                c = sqlite3.connect("file:" + urllib.parse.quote(p) + "?mode=ro&immutable=1", uri=True)
                r = [row[0] for row in c.execute("PRAGMA integrity_check").fetchall()]
                out["sqlite"].append({"path": p, "result": r[0] if r == ["ok"] else "; ".join(r[:3])})
            except Exception as e:
                out["sqlite"].append({"path": p, "result": "error: %s" % e})
print(json.dumps(out))
'

verify_files() { # ns dns idx
  local ns=$1 dns=$2 f="$WORK/$1" i=$3 claim expected pod="drill-check-$3" phase deadline res
  claim=$(jq -r ".[$i].claim" "$f/vols.json")
  expected=$(jq -r ".[$i].expectedBytes" "$f/vols.json")
  jq -n --arg name "$pod" --arg dns "$dns" --arg run "$RUN_ID" --arg image "$CHECK_IMAGE" --arg script "$CHECK_SCRIPT" \
    --arg claim "$claim" --slurpfile vols "$f/vols.json" --argjson i "$i" '
    $vols[0][$i] as $v
    | {apiVersion: "v1", kind: "Pod",
       metadata: {name: $name, namespace: $dns, labels: {"homelab.drill": "true", "homelab.drill/run": $run}},
       spec: {restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false,
              securityContext: ({runAsNonRoot: true, runAsUser: ($v.uid // 65534), seccompProfile: {type: "RuntimeDefault"}}
                                + (if $v.gid != null then {runAsGroup: $v.gid} else {} end)
                                + (if $v.fsGroup != null then {fsGroup: $v.fsGroup} else {} end)),
              containers: [{name: "check", image: $image, command: ["python3", "-c", $script],
                            env: [{name: "PYTHONDONTWRITEBYTECODE", value: "1"}],
                            securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}, readOnlyRootFilesystem: true},
                            resources: {requests: {cpu: "50m", memory: "64Mi"}, limits: {memory: "512Mi"}},
                            volumeMounts: [{name: "v", mountPath: "/v", readOnly: true}]}],
              volumes: [{name: "v", persistentVolumeClaim: {claimName: $claim, readOnly: true}}]}}' \
    | k create -f - >/dev/null 2>"$f/check-$i.err" || {
    record "$ns" "$claim" files FAIL "checker pod rejected: $(tr '\n' ' ' <"$f/check-$i.err" | cut -c1-160)"
    return 0
  }
  deadline=$((SECONDS + POD_TIMEOUT))
  phase=""
  while ((SECONDS < deadline)); do
    phase=$(k -n "$dns" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [[ $phase == Succeeded || $phase == Failed ]] && break
    sleep 10
  done
  if [[ $phase != Succeeded ]]; then
    record "$ns" "$claim" files FAIL "checker pod ended '${phase:-never started}': $(k -n "$dns" logs "$pod" 2>&1 | tail -n 2 | tr '\n' ' ' | cut -c1-160)"
    return 0
  fi
  res=$(k -n "$dns" logs "$pod" | tail -n 1)
  if ! jq -e . >/dev/null 2>&1 <<<"$res"; then
    record "$ns" "$claim" files FAIL "unreadable checker output"
    return 0
  fi
  jq -r --argjson exp "$expected" --argjson tol "$FILE_TOLERANCE_PCT" '
    . as $r
    | (if $exp > 0 then ((($r.bytes - $exp) | fabs) * 100 / $exp) else 0 end) as $pct
    | ([$r.sqlite[] | select(.result != "ok")] | length) as $badsql
    | (if $r.unreadable > 0 then "FAIL"
       elif $r.files == 0 and $exp > 0 then "FAIL"
       elif $badsql > 0 then "FAIL"
       elif $pct > $tol then "FAIL"
       else "PASS" end) as $s
    | $s + "\t" + "\($r.files) files, \($r.bytes)B restored vs \($exp)B in backup (\($pct | floor)% off); sqlite \($r.sqlite | length) checked, \($badsql) bad; unreadable \($r.unreadable)"
      + (if $r.files == 0 and $exp == 0 then " (empty volume, backup was empty too)" else "" end)' <<<"$res" >"$f/check-$i.out"
  record "$ns" "$claim" files "$(cut -f1 "$f/check-$i.out")" "$(cut -f2- "$f/check-$i.out")"
}

assert_no_live_data() { # ns dns
  local ns=$1 dns=$2 f="$WORK/$1" bad
  k get pv -o json >"$f/pv-after.json"
  bad=$(jq -r --arg dns "$dns" '[.items[] | select(.spec.claimRef.namespace == $dns and .spec.nfs != null) | .metadata.name] | join(",")' "$f/pv-after.json")
  if [[ -n $bad ]]; then
    record "$ns" "-" safety FAIL "PV with an in-tree NFS path is bound into $dns: $bad (live NFS reachable from the drill)"
    return 1
  fi
  bad=$(k -n "$dns" get ingresses.networking.k8s.io,certificates.cert-manager.io,externalsecrets.external-secrets.io -o name 2>/dev/null | tr '\n' ' ' || true)
  if [[ -n $bad ]]; then
    record "$ns" "-" safety FAIL "objects that must not exist in $dns: $bad"
    return 1
  fi
  bad=$(k -n "$dns" get services -o json | jq -r '[.items[] | select(.spec.type != "ClusterIP" and .spec.type != "ExternalName") | .metadata.name] | join(",")' || echo "unreadable")
  if [[ -n $bad ]]; then
    record "$ns" "-" safety FAIL "non-ClusterIP Services in $dns: $bad"
    return 1
  fi
  return 0
}

verify_app() { # ns
  local ns=$1 f="$WORK/$1" dns="drill-$1" i n kind hold deadline left
  hold=$(jq -c '[.[] | select(.kind != "postgres") | .app] | unique' "$f/vols.json")
  assert_no_live_data "$ns" "$dns" || return 0

  # free the RWO volumes of the held (never-started) apps and stop any controller-made leftovers
  k -n "$dns" scale deployments --all --replicas=0 >/dev/null 2>&1 || true
  jq -r --argjson pg "$(jq -c '[.[] | select(.kind == "postgres") | .app] | unique' "$f/vols.json")" '
    .items[] | select(.kind == "StatefulSet" and ((.spec.template.metadata.labels.app // "") as $a | ($pg | index($a)) == null)) | .metadata.name' "$f/workloads.json" |
    while read -r sts; do k -n "$dns" scale statefulset "$sts" --replicas=0 >/dev/null 2>&1 || true; done
  deadline=$((SECONDS + 600))
  while ((SECONDS < deadline)); do
    left=$(k -n "$dns" get pods -o json | jq --argjson hold "$hold" '[.items[] | select((.metadata.labels.app // "") as $a | ($hold | index($a)) != null)] | length' || true)
    [[ $left == 0 ]] && break
    sleep 10
  done

  n=$(jq length "$f/vols.json")
  for ((i = 0; i < n; i++)); do
    kind=$(jq -r ".[$i].kind" "$f/vols.json")
    if [[ $kind == postgres ]]; then
      verify_postgres "$ns" "$dns" "$i"
    else
      verify_files "$ns" "$dns" "$i"
    fi
  done
}

TRACK_PVS=()

save_diagnostics() { # ns
  local ns=$1 dns="drill-$1" rname
  rname=$(restore_name "$ns")
  mkdir -p "$DIAG_DIR"
  k -n "$VNS" get restores.velero.io "$rname" -o yaml >"$DIAG_DIR/$rname.restore.yaml" 2>&1 || true
  timeout 180 velero --kubecontext "$CTX" --namespace "$VNS" restore describe "$rname" --details >"$DIAG_DIR/$rname.describe.txt" 2>&1 || true
  timeout 180 velero --kubecontext "$CTX" --namespace "$VNS" restore logs "$rname" >"$DIAG_DIR/$rname.log" 2>&1 || true
  k -n "$VNS" get podvolumerestores.velero.io -l "velero.io/restore-name=$rname" -o yaml >"$DIAG_DIR/$rname.pvr.yaml" 2>&1 || true
  k -n "$dns" get pods,pvc,events -o wide >"$DIAG_DIR/$rname.namespace.txt" 2>&1 || true
}

untrack() { # ns
  local keep=() t
  for t in "${TRACK_APPS[@]}"; do [[ $t == "$1" ]] || keep+=("$t"); done
  TRACK_APPS=("${keep[@]}")
}

cleanup_app() { # ns
  local ns=$1 dns="drill-$1" rname cm pv rc=0 deadline
  rname=$(restore_name "$ns")
  cm="homelab-drill-$ns-$RUN_ID"
  guard_drill_ns "$dns"

  if k -n "$VNS" get restores.velero.io "$rname" >/dev/null 2>&1; then
    if is_drill_labelled restores.velero.io "$rname" "$VNS"; then
      v restore delete "$rname" --confirm >/dev/null 2>&1 || { log "could not delete Restore $rname"; rc=1; }
    else
      log "refusing to delete Restore $rname: not labelled homelab.drill=true"; rc=1
    fi
  fi

  if k get namespace "$dns" >/dev/null 2>&1; then
    if is_drill_labelled namespace "$dns"; then
      while read -r pv; do [[ -n $pv ]] && TRACK_PVS+=("$pv"); done < <(k -n "$dns" get pvc -o json 2>/dev/null | jq -r '.items[].spec.volumeName // empty')
      log "deleting namespace $dns"
      k delete namespace "$dns" --wait=false >/dev/null 2>&1 || rc=1
      if ! k wait --for=delete "namespace/$dns" --timeout="${CLEANUP_TIMEOUT}s" >/dev/null 2>&1; then
        log "namespace $dns still terminating after ${CLEANUP_TIMEOUT}s"; rc=1
      fi
    else
      log "refusing to delete namespace $dns: not labelled homelab.drill=true"; rc=1
    fi
  fi

  deadline=$((SECONDS + CLEANUP_TIMEOUT))
  for pv in "${TRACK_PVS[@]}"; do
    while k get pv "$pv" >/dev/null 2>&1 && ((SECONDS < deadline)); do sleep 10; done
    if k get pv "$pv" >/dev/null 2>&1; then log "PV $pv (from $dns) still exists: leaked volume, check Ceph"; rc=1; fi
  done
  TRACK_PVS=()

  if k -n "$VNS" get configmap "$cm" >/dev/null 2>&1; then
    if is_drill_labelled configmap "$cm" "$VNS"; then k -n "$VNS" delete configmap "$cm" >/dev/null || rc=1; else log "refusing to delete ConfigMap $cm"; rc=1; fi
  fi
  for kind in validatingadmissionpolicybindings.admissionregistration.k8s.io validatingadmissionpolicies.admissionregistration.k8s.io; do
    if k get "$kind" "homelab-drill-$ns-$RUN_ID" >/dev/null 2>&1; then
      if is_drill_labelled "$kind" "homelab-drill-$ns-$RUN_ID"; then k delete "$kind" "homelab-drill-$ns-$RUN_ID" >/dev/null || rc=1; else log "refusing to delete $kind"; rc=1; fi
    fi
  done
  return "$rc"
}

execute_app() { # ns
  local ns=$1 f="$WORK/$1" dns="drill-$1" rname phase t0=$SECONDS expect got name
  rname=$(restore_name "$ns")
  name="homelab-drill-$ns-$RUN_ID"
  TRACK_APPS+=("$ns")
  log "[$ns] creating $dns"
  create_namespace "$ns" || { record "$ns" "-" setup FAIL "could not create namespace $dns"; return 0; }

  log "[$ns] installing pod admission guard $name"
  policy_json "$ns" | k create -f - >/dev/null || { record "$ns" "-" guard FAIL "could not create the admission policy; nothing was restored"; return 0; }
  local denied=0 allowed=0 out
  for _ in $(seq 1 30); do
    out=$(canary_pod "$dns" 0 | k create --dry-run=server -f - 2>&1 || true)
    if grep -q 'homelab-drill: this pod is not permitted' <<<"$out"; then denied=1; break; fi
    sleep 2
  done
  ((denied)) || { record "$ns" "-" guard FAIL "admission guard never denied the unlabelled canary pod; nothing was restored"; return 0; }
  if canary_pod "$dns" 1 | k create --dry-run=server -f - >/dev/null 2>&1; then allowed=1; fi
  ((allowed)) || { record "$ns" "-" guard FAIL "admission guard rejects the labelled checker pod; nothing was restored"; return 0; }

  log "[$ns] creating resource modifiers ConfigMap"
  jq -n --arg name "$name" --arg vns "$VNS" --arg run "$RUN_ID" --slurpfile rules "$f/rules.json" '
    {apiVersion: "v1", kind: "ConfigMap",
     metadata: {name: $name, namespace: $vns, labels: {"homelab.drill": "true", "homelab.drill/run": $run}},
     data: {"rules.json": ($rules[0] | tojson)}}' | k create -f - >/dev/null || { record "$ns" "-" setup FAIL "could not create the resource modifier ConfigMap; nothing was restored"; return 0; }

  assert_restore_spec "$ns" || { record "$ns" "-" guard FAIL "velero would drop a resource filter from the Restore spec; nothing was restored"; return 0; }
  log "[$ns] velero restore create $rname from $(jq -r .name "$f/backup.json")"
  mapfile -t args < <(restore_args "$ns")
  v "${args[@]}" >/dev/null || { record "$ns" "-" restore FAIL "velero restore create failed"; return 0; }
  phase=$(wait_restore "$rname") || true
  log "[$ns] restore phase: $phase"
  if [[ $phase != Completed ]]; then
    save_diagnostics "$ns"
    record "$ns" "-" restore FAIL "restore ended '$phase'; diagnostics in $DIAG_DIR/$rname.*"
    return 0
  fi
  expect=$(jq '.pvbs | length' "$f/backup.json")
  got=$(k -n "$VNS" get podvolumerestores.velero.io -l "velero.io/restore-name=$rname" -o json | jq '[.items[] | select(.status.phase == "Completed")] | length')
  if [[ $got != "$expect" ]]; then
    save_diagnostics "$ns"
    record "$ns" "-" restore FAIL "$got of $expect PodVolumeRestores Completed; diagnostics in $DIAG_DIR/$rname.*"
    return 0
  fi
  record "$ns" "-" restore PASS "$got/$expect PodVolumeRestores Completed in $((SECONDS - t0))s"
  verify_app "$ns"
  save_diagnostics "$ns"
}

# --------------------------------------------------------- cleanup of strays

cleanup_labelled() { # prints or deletes everything labelled homelab.drill=true
  local dry=$((1 - EXECUTE)) ns name rc=0 pvs pv
  for ns in $(k get namespaces -l homelab.drill=true -o name | sed 's|namespace/||'); do
    guard_drill_ns "$ns"
    k -n "$ns" get pvc -o json | jq -r '.items[].spec.volumeName // empty' >>"$WORK/leak-pvs.txt" || true
    echo "namespace $ns"
    ((dry)) || k delete namespace "$ns" --wait=false >/dev/null || rc=1
  done
  for name in $(k -n "$VNS" get restores.velero.io -l homelab.drill=true -o name | sed 's|.*/||'); do
    echo "restore $name"
    ((dry)) || v restore delete "$name" --confirm >/dev/null || rc=1
  done
  for name in $(k -n "$VNS" get configmaps -l homelab.drill=true -o name | sed 's|.*/||'); do
    echo "configmap $VNS/$name"
    ((dry)) || k -n "$VNS" delete configmap "$name" >/dev/null || rc=1
  done
  for name in $(k get validatingadmissionpolicybindings.admissionregistration.k8s.io -l homelab.drill=true -o name); do
    echo "$name"
    ((dry)) || k delete "$name" >/dev/null || rc=1
  done
  for name in $(k get validatingadmissionpolicies.admissionregistration.k8s.io -l homelab.drill=true -o name); do
    echo "$name"
    ((dry)) || k delete "$name" >/dev/null || rc=1
  done
  if [[ -s "$WORK/leak-pvs.txt" ]]; then
    pvs=$(sort -u "$WORK/leak-pvs.txt")
    echo "expected to disappear once the namespaces are gone (verify with kubectl get pv): $(echo "$pvs" | tr '\n' ' ')"
  fi
  for pv in $(k get pv -l velero.io/restore-name -o json | jq -r '.items[] | select(.spec.claimRef.namespace // "" | startswith("drill-")) | .metadata.name'); do
    echo "stray PV $pv (claimRef in a drill namespace): inspect, then delete by hand"
  done
  ((dry)) && echo "dry run: nothing deleted (add --execute)"
  return "$rc"
}

# ----------------------------------------------------------------- reporting

print_results() {
  [[ -s $RESULTS ]] || return 0
  echo
  {
    printf 'APP\tVOLUME\tKIND\tRESULT\tDETAIL\n'
    cat "$RESULTS"
  } | column -t -s $'\t'
  echo
  awk -F'\t' '{c[$4]++} END {printf "PASS=%d WARN=%d FAIL=%d\n", c["PASS"], c["WARN"], c["FAIL"]}' "$RESULTS"
}

finish() {
  local rc=$?
  trap - EXIT INT TERM
  if ((EXECUTE && ${#TRACK_APPS[@]} > 0)); then
    local ns
    for ns in "${TRACK_APPS[@]}"; do
      cleanup_app "$ns" || CLEANUP_FAILED=1
    done
  fi
  print_results
  if ((CLEANUP_FAILED)); then
    echo "CLEANUP INCOMPLETE: run '$PROG --cleanup --execute' and check 'kubectl get ns,pv' for drill-* leftovers" >&2
    rc=3
  elif ((rc == 0 && EXECUTE)) && grep -q $'\tFAIL\t' "$RESULTS" 2>/dev/null; then
    rc=1
  fi
  rm -rf "$WORK"
  exit "$rc"
}

# --------------------------------------------------------------------- main

trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

guard_cluster
if ((CLEANUP_ONLY)); then
  cleanup_labelled
  exit 0
fi
load_state

mapfile -t DISCOVERED < <(discover_apps)
if ((ALL)); then
  APPS=("${DISCOVERED[@]}")
else
  for a in "${APPS[@]}"; do
    [[ " ${DISCOVERED[*]} " == *" $a "* ]] || die "$a has no running pod annotated $ANNOTATION"
  done
fi

if k get namespaces -l homelab.drill=true -o name | grep -q .; then
  ((EXECUTE)) && die "labelled drill namespaces already exist: run '$PROG --cleanup --execute' first"
  log "warning: leftover drill namespaces exist (run --cleanup)"
fi

REFUSED=0
for a in "${APPS[@]}"; do
  build_plan "$a"
  print_plan "$a"
  ((PLAN_OK)) || REFUSED=1
done

if ((!EXECUTE)); then
  echo
  echo "dry run: nothing was created. Re-run with --execute to perform this plan."
  ((REFUSED)) && echo "some apps are REFUSED and would be recorded as FAIL" >&2
  exit 0
fi

if ((!ASSUME_YES)); then
  [[ -t 0 ]] || die "--execute needs a terminal for confirmation (or --yes)"
  read -r -p "Create drill namespaces and Velero restores on '$CTX' for: ${APPS[*]} ? Type the context name to continue: " answer
  [[ $answer == "$CTX" ]] || die "not confirmed"
fi

exec 9>"/tmp/${PROG}.lock"
flock -n 9 || die "another restore drill holds /tmp/${PROG}.lock"

for a in "${APPS[@]}"; do
  build_plan "$a"
  if ((!PLAN_OK)); then
    record "$a" "-" plan FAIL "refused: $(tr '\n' ';' <"$WORK/$a/issues.txt" | cut -c1-200)"
    continue
  fi
  execute_app "$a" || true
  if ! cleanup_app "$a"; then
    CLEANUP_FAILED=1
    log "cleanup of $a incomplete; stopping before the next app"
    break
  fi
  untrack "$a"
done
