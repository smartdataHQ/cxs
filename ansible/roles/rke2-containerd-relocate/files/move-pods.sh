#!/usr/bin/env bash
# Move every pod that can run elsewhere off a cordoned node before its runtime
# stops, so only pods tied to the node's volumes see the downtime.
# - Deployments: single-replica ones get a rollout restart (the new pod starts
#   on another node first); for the rest, one pod at a time is deleted and the
#   Deployment must be available again before the next.
# - StatefulSet pods without volumes (e.g. Tailscale proxies) and Longhorn
#   share managers (the servers behind RWX volumes) are deleted and must be
#   Ready again elsewhere before the next.
# StatefulSet pods with volumes, operator-managed and DaemonSet pods stay and
# restart in place.
set -euo pipefail
node=$1
pods() {
  kubectl get pods -A --field-selector "spec.nodeName=$node,status.phase=Running" -o json | jq -r "$1"
}

pods '.items[] | select(.metadata.ownerReferences[0].kind == "ReplicaSet")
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

pods '.items[] | select((.metadata.ownerReferences[0].kind == "StatefulSet"
                         and ([.spec.volumes[]? | select(.persistentVolumeClaim)] | length) == 0)
                        or .metadata.ownerReferences[0].kind == "ShareManager")
      | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns pod; do
    kubectl delete pod -n "$ns" "$pod" --timeout=5m
    for _ in $(seq 60); do
      [ "$(kubectl get pod -n "$ns" "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] && break
      sleep 5
    done
    echo "pod/$pod restarted on $(kubectl get pod -n "$ns" "$pod" -o jsonpath='{.spec.nodeName}')"
  done
