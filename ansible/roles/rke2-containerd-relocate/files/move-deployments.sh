#!/usr/bin/env bash
# Move every Deployment pod off a cordoned node before its runtime stops.
# Single-replica Deployments get a rollout restart, so the new pod starts on
# another node first. For the rest, one pod at a time is deleted and the
# Deployment must be available again before the next. StatefulSet, operator
# and DaemonSet pods stay and restart in place.
set -euo pipefail
node=$1
kubectl get pods -A --field-selector "spec.nodeName=$node,status.phase=Running" -o json |
  jq -r '.items[] | select(.metadata.ownerReferences[0].kind == "ReplicaSet")
         | "\(.metadata.namespace) \(.metadata.name) \(.metadata.ownerReferences[0].name)"' |
  while read -r ns pod rs; do
    deploy=$(kubectl get rs -n "$ns" "$rs" -o jsonpath='{.metadata.ownerReferences[0].name}')
    [ -n "$deploy" ] || continue
    if [ "$(kubectl get deploy -n "$ns" "$deploy" -o jsonpath='{.spec.replicas}')" -le 1 ]; then
      kubectl rollout restart -n "$ns" "deploy/$deploy"
    else
      kubectl delete pod -n "$ns" "$pod" --timeout=5m
    fi
    kubectl rollout status -n "$ns" "deploy/$deploy" --timeout=10m
  done
