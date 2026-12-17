#!/usr/bin/env bash
# Read-only cluster health snapshot. Run before changing anything (baseline) and again
# after each wave; diff the two to separate "we broke it" from "it was already broken".
#   health.sh > /tmp/health-before.txt ; ... ; health.sh > /tmp/health-after.txt ; diff -u before after
# Everything here is get/describe/logs only.
set -uo pipefail

section() { printf '\n=== %s ===\n' "$1"; }

section "nodes (Talos / kubelet versions)"
kubectl get nodes -o custom-columns=NAME:.metadata.name,STATUS:.status.conditions[-1].type,OS:.status.nodeInfo.osImage,KUBELET:.status.nodeInfo.kubeletVersion --no-headers

section "ArgoCD applications (sync/health/revision)"
kubectl get applications -n argocd --no-headers \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REV:.status.sync.revision 2>&1 | cut -c1-90

section "helm releases"
helm list -A --no-headers 2>&1 | awk '{print $1, $2, $9, $10}' | sort

section "pods not Running/Completed, or restarting"
kubectl get pods -A --no-headers 2>&1 | awk '$4!="Running" && $4!="Completed" {print} $4=="Running" {split($5,a," "); if (a[1]+0>5) print "RESTARTS>5:", $0}' | cut -c1-150

section "workloads not fully available"
kubectl get deploy,sts,ds -A --no-headers 2>&1 | awk '{split($3,r,"/"); if ($3 ~ /\// && r[1]!=r[2]) print}' | cut -c1-150

section "certificates not Ready"
kubectl get certificates -A --no-headers 2>&1 | awk '$3!="True"' | cut -c1-150

section "ingress controller reachable (LoadBalancer IP)"
kubectl get svc -n ingress-nginx -o custom-columns=NAME:.metadata.name,IP:.status.loadBalancer.ingress[0].ip,TYPE:.spec.type --no-headers 2>&1

section "velero: location, schedule, newest 5 backups"
kubectl get backupstoragelocations,schedules -n velero --no-headers 2>&1 | cut -c1-120
kubectl get backups -n velero --sort-by=.metadata.creationTimestamp --no-headers \
  -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,DONE:.status.completionTimestamp,ERR:.status.errors,WARN:.status.warnings 2>&1 | tail -5
echo "backup phase counts:"
kubectl get backups -n velero --no-headers -o custom-columns=P:.status.phase 2>&1 | sort | uniq -c
echo "newest COMPLETED backup:"
kubectl get backups -n velero --no-headers -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,DONE:.status.completionTimestamp 2>&1 \
  | awk '$2=="Completed"' | sort -k3 | tail -1

section "PVCs not Bound"
kubectl get pvc -A --no-headers 2>&1 | awk '$3!="Bound"' | cut -c1-150

section "warning events (last hour, excluding noise)"
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp --no-headers 2>&1 | tail -15 | cut -c1-200

section "running images (unique, by namespace)"
kubectl get pods -A -o go-template='{{range .items}}{{$ns := .metadata.namespace}}{{range .spec.initContainers}}{{$ns}} {{.image}}{{"\n"}}{{end}}{{range .spec.containers}}{{$ns}} {{.image}}{{"\n"}}{{end}}{{end}}' 2>&1 | sort -u | cut -c1-200
