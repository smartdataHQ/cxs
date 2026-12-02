#!/bin/bash
# Moves RKE2's containerd store to a data disk and bind-mounts it back: the
# node-side steps of ansible/roles/rke2-containerd-relocate, runnable without
# sudo. Used for typhoon, nexus, ethos and kosmos on 2026-12-01/02. It must run
# as a systemd unit so it outlives rke2-killall. From a machine with kubectl:
#
#   N=<node>; ENV=""   # kosmos: ENV="--setenv=DST=/var/lib/longhorn-data/rke2/containerd --setenv=MNT=/var/lib/longhorn-data"
#   B=$(base64 < scripts/rke2/containerd-relocate.sh | tr -d '\n')
#   kubectl debug node/$N --profile=sysadmin --image=busybox:1.36 -q --attach=true -- \
#     chroot /host sh -c "echo $B | base64 -d > /var/tmp/containerd-relocate.sh && chmod 755 /var/tmp/containerd-relocate.sh"
#   run() { kubectl debug node/$N --profile=sysadmin --image=busybox:1.36 -q --attach=true -- \
#     chroot /host nsenter -t 1 -m -u -i -n -p -- systemd-run --unit=containerd-relocate-$1 --collect $ENV /var/tmp/containerd-relocate.sh $1; }
#   run copy     # pass 1 while the node runs; wait for PASS1_DONE in /var/log/containerd-relocate.log
#   # cordon, run ansible/roles/rke2-containerd-relocate/files/move-pods.sh $N, check every cluster
#   run switch   # ~2 min down; SWITCH_DONE or ROLLED_BACK in the log. Uncordon as soon as Ready.
#
# Usage on the node: $0 copy|switch
set -u
SRC=/var/lib/rancher/rke2/agent/containerd
DST=${DST:-/data/rke2/containerd}
MNT=${MNT:-/data}
BAK=/var/lib/rancher/rke2/agent/containerd.pre-relocate
SVC=$(systemctl is-enabled --quiet rke2-server && echo rke2-server || echo rke2-agent)
DROPIN=/etc/systemd/system/$SVC.service.d/10-containerd-on-data.conf
LOG=/var/log/containerd-relocate.log
exec >>"$LOG" 2>&1
chmod 644 "$LOG"
log() { echo "$(date +%H:%M:%S) $*"; }

mountpoint -q "$SRC" && { log "ALREADY_DONE $SRC is a mount"; exit 0; }

case "${1:-}" in
copy)
  mountpoint -q "$MNT" || { log "FAIL $MNT is not a separate filesystem"; exit 1; }
  need=$(du -xsb "$SRC" | cut -f1); avail=$(df -B1 --output=avail "$MNT" | tail -1)
  [ "$avail" -gt $((2 * need)) ] || { log "FAIL $MNT has $avail bytes free, store is $need"; exit 1; }
  mkdir -p "$DST" && chmod 700 "$DST"
  log "PASS1_START store=$((need / 1000000000))G"
  ionice -c2 -n7 nice -n10 rsync -aHAXSx --numeric-ids --delete "$SRC/" "$DST/"; rc=$?
  [ $rc = 0 ] || [ $rc = 24 ] || { log "FAIL pass 1 rsync rc=$rc"; exit 1; }
  log "PASS1_DONE"
  ;;
switch)
  rollback() {
    log "ROLLBACK because: $1"
    systemctl stop "$SVC"
    /usr/local/bin/rke2-killall.sh >/dev/null 2>&1
    umount "$SRC" 2>/dev/null
    sed -i "\| $SRC none bind|d" /etc/fstab
    rm -f "$DROPIN"
    systemctl daemon-reload
    if [ -d "$BAK" ] && ! mountpoint -q "$SRC"; then
      { [ ! -e "$SRC" ] || rmdir "$SRC"; } && mv "$BAK" "$SRC"
    fi
    systemctl start "$SVC"
    log "ROLLED_BACK $SVC=$(systemctl is-active "$SVC")"
    exit 1
  }
  [ -d "$DST" ] || { log "FAIL run copy first"; exit 1; }
  log "STOPPING $SVC"
  systemctl stop "$SVC" || rollback "stop failed"
  /usr/local/bin/rke2-killall.sh >/dev/null 2>&1 || rollback "killall failed"
  log "PASS2_START"
  rsync -aHAXSx --numeric-ids --delete "$SRC/" "$DST/" || rollback "pass 2 rsync failed"
  mv "$SRC" "$BAK" || rollback "mv failed"
  mkdir "$SRC"
  echo "$DST $SRC none bind,x-systemd.requires-mounts-for=$MNT 0 0" >>/etc/fstab
  systemctl daemon-reload
  mount "$SRC" || rollback "mount failed"
  mkdir -p "$(dirname "$DROPIN")"
  printf '[Unit]\nRequiresMountsFor=%s\n' "$SRC" >"$DROPIN"
  systemctl daemon-reload
  log "STARTING $SVC on $(findmnt -no SOURCE "$SRC")"
  systemctl start "$SVC" || rollback "start failed"
  for _ in $(seq 60); do
    curl -sf http://127.0.0.1:10248/healthz >/dev/null && { log "SWITCH_DONE kubelet healthy"; exit 0; }
    sleep 10
  done
  rollback "kubelet not healthy after 10 minutes"
  ;;
*) log "FAIL usage: $0 copy|switch"; exit 2 ;;
esac
