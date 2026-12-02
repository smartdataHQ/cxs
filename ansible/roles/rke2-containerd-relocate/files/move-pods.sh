#!/usr/bin/env bash
# Move every pod that can run elsewhere off a cordoned node before its runtime
# stops, so only pods tied to the node's volumes see the downtime.
# - Deployments: single-replica ones get a rollout restart (the new pod starts
#   on another node first); for the rest, one pod at a time is deleted and the
#   Deployment must be available again before the next.
# - StatefulSet pods that nothing stands in for, and Longhorn share managers
#   (the servers behind RWX volumes), are deleted and must be Ready again
#   elsewhere before the next. Nothing stands in for a pod without volumes
#   (e.g. Tailscale proxies) or the pod of a single-replica StatefulSet no
#   operator owns (e.g. Overpass). Their Longhorn volumes follow them.
# Pods of replicated StatefulSets keep their peers' majority, so they stay and
# restart in place, as do operator-managed and DaemonSet pods.
set -euo pipefail
node=$1
pods() {
  kubectl get pods -A --field-selector "spec.nodeName=$node,status.phase=Running" -o json | jq -r "$@"
}
# namespace/name of single-replica StatefulSets no operator owns
alone=$(kubectl get sts -A -o json | jq -c '[.items[] | select(.spec.replicas == 1 and .metadata.ownerReferences == null)
  | "\(.metadata.namespace)/\(.metadata.name)"]')

pods '.items[] | select(.metadata.ownerReferences[0].kind == "ReplicaSet")
      | "\(.metadata.namespace) \(.metadata.name) \(.metadata.ownerReferences[0].name)"' |
  while read -r ns pod rs; do
    deploy=$(kubectl get rs -n "$ns" "$rs" -o jsonpath='{.metadata.ownerReferences[0].name}')
    [ -n "$deploy" ] || continue
    if [ "$(kubectl get deploy -n "$ns" "$deploy" -o jsonpath='{.spec.replicas}')" -le 1 ]; then
      kubectl rollout restart -n "$ns" "deploy/$deploy"
    else
      kubectl delete pod -n "$ns" "$pod" --timeout=5m || echo "pod/$pod is still stopping"
    fi
    kubectl rollout status -n "$ns" "deploy/$deploy" --timeout=10m
  done

pods --argjson alone "$alone" '.items[] | (.metadata.namespace + "/") as $ns | .metadata.ownerReferences[0] as $o
      | select(($o.kind == "StatefulSet"
                and (([.spec.volumes[]? | select(.persistentVolumeClaim)] | length) == 0
                     or ($ns + $o.name | IN($alone[]))))
               or $o.kind == "ShareManager")
      | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns pod; do
    kubectl delete pod -n "$ns" "$pod" --timeout=5m || echo "pod/$pod is still stopping"
    for _ in $(seq 60); do
      [ "$(kubectl get pod -n "$ns" "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] && break
      sleep 5
    done
    echo "pod/$pod restarted on $(kubectl get pod -n "$ns" "$pod" -o jsonpath='{.spec.nodeName}')"
  done
