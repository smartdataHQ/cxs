#!/usr/bin/env bash
# Drop stale Longhorn iSCSI sessions on one node: FREE sessions whose volume is
# not attached to that node.
#
#   scripts/longhorn/clean-stale-iscsi.sh NODE
#
# They are left when an engine dies without logging out, e.g. when a containerd
# restart kills the node's instance-manager. Longhorn then cannot attach that
# volume on the node again ("failed to logout target ... (32 - target likely not
# connected)"): iscsid keeps reconnecting to the dead portal and refuses a
# logout meanwhile, even with the session's SCSI devices deleted.
#
# Fix: set node.session.reopen_max=1 on the stale records and restart iscsid;
# iscsid re-adopts every session, gives up on the stale ones after one retry
# and destroys them. Live sessions are untouched. The script compares the live
# sessions, the Longhorn volumes/pods on the node and the kernel's I/O error
# count before and after, and deletes the stale records only if all match.
# Run on typhoon, ethos and kosmos on 2026-12-04: 37 sessions dropped, no
# effect on the live ones.
#
# A LOGGED_IN session to a volume not attached here is a different case (an
# orphaned tgt target in the node's instance-manager): log it out with
# `iscsiadm -m session -r SID -u`, then delete the target with
# `tgtadm --lld iscsi --op delete --mode target --tid N` in that instance-manager.
#
# Root runs through a `kubectl debug` node shell (sudo needs a password); the
# read-only checks use ssh as $NODE_SSH_USER (default stefan).
set -uo pipefail
n=${1:?usage: clean-stale-iscsi.sh NODE}
ssh_user=${NODE_SSH_USER:-stefan}
ip=$(kubectl get node "$n" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
log() { echo "$(date +%T) $n $*"; }
hold() { log "HOLD $*"; exit 1; }
dbg() {
  kubectl debug "node/$n" --profile=sysadmin --image=busybox:1.36 -q --attach=true --quiet -- chroot /host sh -c "$1" 2>&1
  kubectl get pods -n default --no-headers 2>/dev/null | awk '/node-debugger/{print $1}' | xargs -r kubectl delete pod -n default --wait=false >/dev/null 2>&1
}
# target portal state, one line per session (sysfs is world-readable)
sessions() {
  ssh -o BatchMode=yes "$ssh_user@$ip" 'for s in /sys/class/iscsi_session/session*; do [ -e "$s" ] || continue
    c=$(ls -d $s/device/connection*/iscsi_connection/* 2>/dev/null | head -n 1)
    echo "$(cat $s/targetname) $(cat $c/persistent_address 2>/dev/null) $(cat $s/state)"; done'
}
attached() {
  kubectl get volumes.longhorn.io -n longhorn-system -o json | jq -r --arg n "$n" \
    '.items[] | select(.status.currentNodeID == $n) | .metadata.name'
}
# namespace/pod volume robustness restarts/ready for every pod using a volume here
snapshot() {
  kubectl get volumes.longhorn.io -n longhorn-system -o json | jq -r --arg n "$n" '.items[] | .status
    | select(.currentNodeID == $n) as $s | ($s.kubernetesStatus.workloadsStatus // [])[]
    | "\($s.kubernetesStatus.namespace)/\(.podName) \($s.robustness)"' | sort |
  while read -r pod robustness; do
    echo "$pod $robustness $(kubectl get pod -n "${pod%/*}" "${pod#*/}" -o jsonpath='{.status.containerStatuses[*].restartCount}/{.status.containerStatuses[*].ready}' 2>/dev/null)"
  done
}
io_errors() { dbg 'dmesg | grep -c -i -E "I/O error|buffer I/O"' | tail -n 1; }

att=" $(attached | tr '\n' ' ') "
# (a function: bash 3.2 cannot parse a case statement inside $(...))
unattached() { while read -r t p st; do case "$att" in *" ${t##*:} "*) ;; *) echo "$t $p $st" ;; esac; done; }
stale=$(sessions | unattached)
[ -n "$stale" ] || { log "no stale sessions"; exit 0; }
echo "$stale" | awk '$3 != "FREE"' | grep -q . && hold "stale sessions not FREE (see the header): $(echo "$stale" | awk '$3 != "FREE"' | tr '\n' ' ')"
live0=$(sessions | awk '$3 == "LOGGED_IN"' | wc -l | tr -d ' ')
before=$(snapshot); io0=$(io_errors)
log "stale $(echo "$stale" | wc -l | tr -d ' '), live $live0, kernel I/O errors $io0"

updates=$(echo "$stale" | awk '{printf "iscsiadm -m node -T %s -p %s -o update -n node.session.reopen_max -v 1 >/dev/null 2>&1 && echo ok; ", $1, $2}')
log "records updated: $(dbg "$updates" | grep -c '^ok$')"
dbg 'nsenter -t 1 -m -u -i -n -p -- systemctl restart iscsid && nsenter -t 1 -m -u -i -n -p -- systemctl is-active iscsid' | tail -n 1
for _ in $(seq 1 36); do
  free=$(sessions | awk '$3 == "FREE"' | wc -l | tr -d ' ')
  [ "$free" = 0 ] && break
  sleep 10
done
live1=$(sessions | awk '$3 == "LOGGED_IN"' | wc -l | tr -d ' ')
sleep 15
after=$(snapshot); io1=$(io_errors)
log "after: FREE $free, live $live1, kernel I/O errors $io1"
[ "$before" = "$after" ] || { diff <(echo "$before") <(echo "$after"); hold "pods or volumes changed"; }
[ "$free" = 0 ] && [ "$live1" = "$live0" ] && [ "$io1" = "$io0" ] || hold "not clean; stale records kept"
deletes=$(echo "$stale" | awk '{printf "iscsiadm -m node -T %s -p %s -o delete >/dev/null 2>&1 && echo ok; ", $1, $2}')
log "DONE: stale sessions dropped, records deleted: $(dbg "$deletes" | grep -c '^ok$')"
