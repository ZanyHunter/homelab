#!/usr/bin/env bash
# usage: vm-apply-all.sh [node-name]   (workers first, then control planes one at a time; stops at first anomaly)
# With an argument it runs just that node (the canary). Takes an etcd snapshot before the first control plane.
# VMs whose targeted plan has no changes are skipped, so re-running after a stop is safe.
export TALOSCONFIG=$HOME/.talos/prod.yaml
T=$HOME/bin/talosctl-1.14.8
HERE=$(cd "$(dirname "$0")" && pwd)
D=$HOME/homelab-backups/talos-vm-$(date -u +%Y%m%d-%H%M); mkdir -p "$D"; chmod 700 "$D"
# name:ip[:endpoint]
ORDER=(k8s-node-02:192.168.160.8 k8s-node-01:192.168.160.7 k8s-node-00:192.168.160.6
       k8s-ctrl-02:192.168.160.5:192.168.160.3 k8s-ctrl-01:192.168.160.4:192.168.160.3 k8s-ctrl-00:192.168.160.3:192.168.160.4)
only=${1:-}
snap_done=0
for spec in "${ORDER[@]}"; do
  IFS=: read -r name ip ep <<<"$spec"
  [ -n "$only" ] && [ "$only" != "$name" ] && continue
  case "$name" in *ctrl*) if [ $snap_done = 0 ]; then
      "$T" -n 192.168.160.3 etcd snapshot "$D/etcd-pre-controlplanes.db" 2>&1 | tail -1 | cut -c1-100; chmod 600 "$D"/*; snap_done=1; fi;; esac
  echo "===== $(date -u +%T) $name"
  "$HERE/vm-apply-one.sh" "$name" "$ip" "$ep" 2>&1 | tee "/tmp/vm-$name.log"
  grep -q "VM_DONE $name" "/tmp/vm-$name.log" || { echo "STOPPED at $name, see /tmp/vm-$name.log"; exit 1; }
done
echo "ALL_DONE"
