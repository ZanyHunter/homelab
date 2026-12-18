#!/usr/bin/env bash
# usage: vm-apply-one.sh <node-name> <node-ip> [talos-endpoint-ip]
# Roll ONE Talos VM through a Tofu change that reboots it (cpu_type, cores, memory, disk): saved targeted plan ->
# must be exactly one in-place change -> confirm -> drain -> apply that plan -> wait for a new boot_id -> settle.
# CONFIRM=yes skips the question; CHECK_CPU_V3=1 also requires the x86-64-v3 flags in the guest afterwards.
# Stops at the first anomaly and leaves the node cordoned. Used on 2026-12-18 to move all six VMs to x86-64-v3.
export TALOSCONFIG=$HOME/.talos/prod.yaml
T=$HOME/bin/talosctl-1.14.8
name=$1 ip=$2 ep=${3:-}
EP=(); [ -n "$ep" ] && EP=(-e "$ep")
CPS=192.168.160.3,192.168.160.4,192.168.160.5; WKS=192.168.160.6,192.168.160.7,192.168.160.8
TG=$HOME/homelab/tofu/live/prod/talos-cluster
HERE=$(cd "$(dirname "$0")" && pwd)
PLAN=/tmp/vm-$name.tfplan
ts(){ date -u +%T; }
die(){ echo "ABORT: $*"; exit 1; }

kubectl get node "$name" --no-headers | awk '{print "node:",$1,$2}'
kubectl get node "$name" --no-headers | grep -q ' Ready' || die "node not Ready before starting"
bootid() { "$T" "${EP[@]}" -n "$ip" read /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\n'; }
before=$(bootid); [ -n "$before" ] || die "cannot read boot_id of $ip"
echo "$(ts) boot_id before: ${before:0:8}"

echo "$(ts) plan (targeted, saved)"
( cd "$TG" && mise exec -- terragrunt plan -out="$PLAN" -target="proxmox_virtual_environment_vm.nodes[\"$name\"]" ) 2>&1 | sed -r "s/\x1b\[[0-9;]*[A-Za-z]//g" | tee /tmp/vm-$name.plan.txt | grep -v -E '^\s*$' | tail -40
if grep -q 'No changes' /tmp/vm-$name.plan.txt; then echo "$name already matches the config, skipping"; rm -f /tmp/vm-$name.plan.txt "$PLAN"; echo "VM_DONE $name"; exit 0; fi
grep -q 'Plan: 0 to add, 1 to change, 0 to destroy' /tmp/vm-$name.plan.txt || die "plan is not exactly one in-place change (see /tmp/vm-$name.plan.txt); nothing was drained or applied"
if [ "${CONFIRM:-}" != yes ]; then read -r -p "Drain $name and apply this plan? [y/N] " a; [ "$a" = y ] || die "not confirmed; nothing changed"; fi

echo "$(ts) drain $name"
kubectl drain "$name" --ignore-daemonsets --delete-emptydir-data --timeout=10m 2>&1 | grep -E 'cordoned|drained|error|Error|timed out' | tail -3
kubectl get node "$name" --no-headers | grep -q SchedulingDisabled || die "drain did not cordon the node"

echo "$(ts) apply saved plan"
( cd "$TG" && mise exec -- terragrunt apply "$PLAN" ) 2>&1 | grep -v -E '^\s*$' | tail -15
rc=${PIPESTATUS[0]}; shred -u "$PLAN" 2>/dev/null; rm -f /tmp/vm-$name.plan.txt
[ $rc = 0 ] || die "terragrunt apply failed rc=$rc (node left cordoned)"

echo "$(ts) waiting for the VM to come back with a new boot_id"
after=""
for i in $(seq 1 120); do
  after=$(bootid)
  [ -n "$after" ] && [ "$after" != "$before" ] && break
  sleep 10
done
[ -n "$after" ] && [ "$after" != "$before" ] || die "VM did not restart within 20 min (a CPU type change needs a full stop/start: qm stop + qm start on Proxmox); node left cordoned"
echo "$(ts) rebooted, boot_id ${after:0:8}"
for i in $(seq 1 60); do st=$("$T" "${EP[@]}" -n "$ip" get machinestatus -o jsonpath='{.spec.stage}' 2>/dev/null); [ "$st" = running ] && break; sleep 5; done
echo "$(ts) machine stage=$st"
[ "$st" = running ] || die "machine stage is '$st', not running (node left cordoned)"
kubectl wait --for=condition=Ready node/"$name" --timeout=10m 2>&1 | tail -1

if [ "${CHECK_CPU_V3:-}" = 1 ]; then
  flags=$("$T" "${EP[@]}" -n "$ip" read /proc/cpuinfo 2>/dev/null | awk '/^flags/{print; exit}')
  model=$("$T" "${EP[@]}" -n "$ip" read /proc/cpuinfo 2>/dev/null | awk -F: '/model name/{print $2; exit}')
  echo "cpu model:$model"
  miss=""; for f in avx avx2 bmi1 bmi2 fma movbe f16c aes; do echo " $flags " | grep -q " $f " || miss="$miss $f"; done
  echo "flags missing:${miss:- none}"
  case "$miss" in *avx2*|*bmi2*|*fma*) die "guest still lacks x86-64-v3 flags (node left cordoned)";; esac
fi

"$HERE/vm-settle.sh" "$name"
out=$("$T" -n 192.168.160.3 -e 192.168.160.4 health --control-plane-nodes $CPS --worker-nodes $WKS --wait-timeout 5m 2>&1 | tail -2)
echo "health: $(echo "$out" | tail -1)"
case "$name" in *ctrl*) "$T" -n $CPS -e 192.168.160.4 etcd status 2>&1 | awk 'NR>1{print $1,$2,$3,$4,$5,$6,$7,$8,$9}' | column -t;; esac
bad=$(kubectl get pods -A --no-headers | grep -vE ' Completed |kopia-maintain-job' | awk '{split($3,a,"/"); if($4!="Running"||a[1]!=a[2]) print}' | wc -l)
apps=$(kubectl -n argocd get applications --no-headers | awk '$2!="Synced"||$3!="Healthy"' | wc -l)
if [ "$apps" != 0 ]; then
  for a in $(kubectl -n argocd get applications --no-headers | awk '$2=="Unknown"{print $1}'); do kubectl -n argocd annotate application $a argocd.argoproj.io/refresh=hard --overwrite >/dev/null; done
  sleep 45; apps=$(kubectl -n argocd get applications --no-headers | awk '$2!="Synced"||$3!="Healthy"' | wc -l)
fi
echo "$(ts) pods-unhealthy=$bad apps-not-synced-healthy=$apps"
if [ "$bad" != 0 ] || [ "$apps" != 0 ] || ! echo "$out" | grep -q -i ok; then die "anomaly after $name"; fi
echo "VM_DONE $name"
