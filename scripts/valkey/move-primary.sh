#!/usr/bin/env bash
# Move the Valkey primary (valkey-0) off a cordoned node and reopen it.
# Run from a machine with kubectl access; cordon the node first. Runbook:
# ansible/README.md, "Valkey primary".
# Qualifies only on a clean comparison: both replicas stopped at the same
# offset, and every live key of the frozen replica exists on the restarted
# primary with the same value and expiry (valkey-digest.lua, valkey-compare.py).
set -uo pipefail
S=$(cd "$(dirname "$0")" && pwd)   # valkey-digest.lua, valkey-compare.py
W=$(mktemp -d)                       # digests of this run
log() { echo "$(date +%H:%M:%S) $*"; }
v() { kubectl exec -n keydb "$1" -c valkey -- valkey-cli "${@:2}" 2>/dev/null | tr -d '\r'; }
field() { v "$1" info "$2" | sed -n "s/^$3://p"; }
digest() {
  kubectl exec -i -n keydb "$1" -c valkey -- sh -c 'export VALKEYCLI_AUTH=$(cat /credentials/operator)
    sha=$(valkey-cli --user operator -x SCRIPT LOAD | tr -d "\r"); valkey-cli --user operator --raw EVALSHA_RO "$sha" 0' \
    < "$S/valkey-digest.lua" | sort > "$2"
}

from=$(kubectl get pod -n keydb valkey-0 -o jsonpath='{.spec.nodeName}')
[ "$(kubectl get node "$from" -o jsonpath='{.spec.unschedulable}')" = true ] || { log "ABORT $from is not cordoned"; exit 1; }
for r in valkey-1 valkey-2; do
  [ "$(field $r replication master_link_status)" = up ] || { log "ABORT $r is not replicating"; exit 1; }
done

log "STOP valkey-0 on $from (Valkey closes now)"
kubectl delete pod -n keydb valkey-0 --wait=true --timeout=180s >/dev/null || { log "ABORT delete failed"; exit 1; }

# Replicas are frozen once the primary is gone: take their final state while
# the volume moves.
o1=$(field valkey-1 replication master_repl_offset); o2=$(field valkey-2 replication master_repl_offset)
digest valkey-1 "$W/replica.digest"
log "REPLICAS offsets $o1 / $o2, $(wc -l < "$W/replica.digest" | tr -d ' ') live keys digested"

until [ "$(kubectl get pod -n keydb valkey-0 -o jsonpath='{.status.containerStatuses[?(@.name=="valkey")].started}' 2>/dev/null)" = true ] &&
      [ "$(field valkey-0 persistence loading)" = 0 ] && [ "$(field valkey-0 replication role)" = master ]; do sleep 2; done
to=$(kubectl get pod -n keydb valkey-0 -o jsonpath='{.spec.nodeName}')
log "LOADED valkey-0 on $to, dbsize $(v valkey-0 dbsize)"

digest valkey-0 "$W/primary.digest"
now_ms=$(v valkey-0 time | head -1)000
result=$(python3 "$S/valkey-compare.py" "$W/replica.digest" "$W/primary.digest" "$now_ms"); clean=$?
if [ "$o1" != "$o2" ] || [ -z "$o1" ] || [ "$clean" != 0 ]; then
  log "HOLD comparison not clean (offsets $o1/$o2): $result"
  log "Valkey stays closed"
  exit 2
fi
log "COMPARED clean: offsets equal, $result"

run_id=$(field valkey-0 server run_id); replid=$(field valkey-0 replication master_replid)
kubectl exec -n keydb valkey-0 -c valkey -- sh /config/qualify.sh "$run_id" "$replid" || { log "HOLD qualify.sh failed"; exit 3; }
log "QUALIFIED (reads open)"
until [ "$(field valkey-0 replication connected_slaves)" = 2 ] &&
      [ "$(field valkey-1 replication master_link_status)" = up ] &&
      [ "$(field valkey-2 replication master_link_status)" = up ]; do sleep 2; done
kubectl exec -n keydb valkey-0 -c valkey -- sh /config/open-writes.sh || { log "HOLD open-writes.sh failed"; exit 4; }
[ "$(v valkey-0 set relocate:writecheck ok EX 30)" = OK ] && sleep 1 &&
  [ "$(v valkey-2 get relocate:writecheck)" = ok ] || { log "HOLD write check failed"; exit 5; }
log "OPEN writes replicate (Valkey reopened)"
