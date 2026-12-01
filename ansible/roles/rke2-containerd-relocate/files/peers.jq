# Every replicated workload (StatefulSet, Postgres, Kafka, ...) with a pod on
# $node must have all its pods Ready, so losing this node leaves the rest whole.
[.items[] | select(.status.phase == "Running" or .status.phase == "Pending")
  | {node: .spec.nodeName, owner: (.metadata.ownerReferences[0] // {}),
     name: "\(.metadata.namespace)/\(.metadata.name)",
     ready: ([.status.conditions[]? | select(.type == "Ready")][0].status == "True")}] as $pods
| ([$pods[] | select(.node == $node and (.owner.kind | IN("ReplicaSet", "DaemonSet", "Job", "Node") | not)) | .owner.uid] | unique) as $owners
| $pods[] | select(.owner.uid as $u | $owners | index($u)) | select(.ready | not)
| "\(.name) (\(.owner.kind)/\(.owner.name)) is not Ready"
