#!/usr/bin/env bash
# usage: vm-settle.sh <node-name>  -- uncordon, delete Failed pods, wait for all pods healthy (max 10 min)
export TALOSCONFIG=$HOME/.talos/prod.yaml
kubectl uncordon "$1" | tail -1
kubectl delete pods -A --field-selector=status.phase=Failed --no-headers 2>&1 | grep -c deleted | sed 's/^/deleted failed pods: /'
for i in $(seq 1 60); do
  bad=$(kubectl get pods -A --no-headers | grep -vE ' (Running|Completed) |kopia-maintain' | grep -v -E 'Running +[0-9]+' | wc -l)
  notready=$(kubectl get pods -A --no-headers | grep -v kopia-maintain | awk '$4=="Running"{split($3,a,"/"); if(a[1]!=a[2]) print}' | wc -l)
  [ "$bad" = 0 ] && [ "$notready" = 0 ] && break
  sleep 10
done
echo "settle: not-running=$bad not-ready=$notready after $((i*10))s"
kubectl get pods -A --no-headers | grep -vE ' Completed ' | awk '{split($3,a,"/"); if($4!="Running"||a[1]!=a[2]) print $1"/"$2" "$3" "$4}' | head -10
kubectl -n velero get backupstoragelocation --no-headers | awk '{print "BSL",$1,$2}'
