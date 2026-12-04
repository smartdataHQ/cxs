# Data Layer Infrastructure Monitoring

This Ansible configuration deploys comprehensive monitoring for the c001db{1:3} data layer nodes to address critical RAID-0 risks and prevent storage crises.

## Quick Start

### Deploy Monitoring
```bash
# Test connectivity
ansible data_nodes -m ping

# Deploy full monitoring stack
ansible-playbook playbooks/data-layer-monitoring.yml

# Verify deployment
ansible data_nodes -m shell -a "systemctl status node_exporter"
```

### Validate Metrics
```bash
# Check node exporter endpoints
curl http://c001db1:9100/metrics | head -20
curl http://c001db2:9100/metrics | head -20  
curl http://c001db3:9100/metrics | head -20

# Check custom metrics
curl -s http://c001db1:9100/metrics | grep -E "(smart_|minio_|loop_device_)"
```

## Architecture Overview

### Monitoring Components

1. **Node Exporter (Port 9100)**
   - System metrics (CPU, memory, network, disk I/O)
   - Process monitoring
   - Systemd service status

2. **SMART Monitoring (Every 5 minutes)**
   - NVMe drive health status
   - Temperature monitoring  
   - Wear level tracking
   - Error count monitoring
   - RAID array status

3. **MinIO Health Checks (Every minute)**
   - Service status monitoring
   - API response time tracking
   - Storage usage metrics

4. **Loop Device Monitoring (Every 2 minutes)**
   - Capacity tracking (prevents 100% storage crisis)
   - Usage percentage alerts
   - Mount status verification

### Critical Metrics

| Metric | Purpose | Alert Threshold |
|--------|---------|----------------|
| `smart_device_health` | Drive failure detection | == 0 (CRITICAL) |
| `smart_temperature_celsius` | Drive temperature | > 70°C (CRITICAL) |
| `loop_device_usage_percent` | Storage capacity | > 90% (CRITICAL) |
| `minio_service_status` | MinIO availability | == 0 (CRITICAL) |
| `up{job="data-layer-nodes"}` | Node availability | == 0 (CRITICAL) |

## Risk Mitigation

### RAID-0 Risks Addressed
- **Single Drive Failure Detection**: SMART monitoring on all 6 NVMe drives
- **Predictive Failure Alerts**: Temperature and wear level monitoring
- **Storage Capacity Crises**: Proactive alerts before reaching 100% usage
- **Service Health**: MinIO and ClickHouse availability monitoring

### Recent Storage Crisis Prevention
The monitoring stack specifically addresses the recent MinIO storage crisis:
- **Loop device capacity tracking** prevents 100% storage scenarios
- **Growth rate monitoring** enables proactive capacity planning
- **Backup operation health** ensures pgBackRest continues working

## Integration with Kubernetes

### Prometheus Configuration
Add the scrape configuration to your existing Prometheus:
```bash
kubectl apply -f ../monitoring/prometheus/data-layer-scrape-config.yml
```

### Alerting Rules  
Deploy critical alerting rules:
```bash
kubectl apply -f ../monitoring/prometheus/data-layer-alerts.yml
```

### Grafana Dashboard
Import the dashboard:
```bash
# Copy dashboard JSON to Grafana or use ConfigMap
kubectl create configmap grafana-data-layer-dashboard \
  --from-file=../monitoring/grafana/data-layer-overview-dashboard.json \
  -n monitoring
```

## Troubleshooting

### Node Exporter Issues
```bash
# Check service status
ansible data_nodes -m shell -a "systemctl status node_exporter"

# Check logs
ansible data_nodes -m shell -a "journalctl -u node_exporter -f"

# Test metrics endpoint
ansible data_nodes -m uri -a "url=http://localhost:9100/metrics"
```

### Custom Metrics Issues
```bash
# Check textfile collector
ansible data_nodes -m shell -a "ls -la /var/lib/node_exporter/textfile_collector/"

# Run SMART script manually
ansible data_nodes -m shell -a "/usr/local/bin/smart_metrics.sh"

# Check cron jobs
ansible data_nodes -m shell -a "crontab -l"
```

### SMART Monitoring Issues
```bash
# Test SMART on specific drive
ansible data_nodes -m shell -a "smartctl -H /dev/nvme0n1"

# Check available drives
ansible data_nodes -m shell -a "lsblk | grep nvme"
```

## Maintenance

### Update Node Exporter
1. Update `node_exporter_version` in `inventories/data-layer.ini`
2. Run: `ansible-playbook playbooks/data-layer-monitoring.yml`

### Add New Metrics
1. Create new script in `roles/node-exporter/templates/`
2. Add cron job in `roles/node-exporter/tasks/main.yml`
3. Deploy: `ansible-playbook playbooks/data-layer-monitoring.yml`

## Security Considerations

- Node exporter runs on port 9100 (ensure firewall allows Prometheus scraping)
- Scripts run as root for hardware access (SMART data requires root)
- SSH key authentication required for Ansible
- Metrics contain no sensitive data (hardware status only)

## Expected Outcomes

1. **Proactive Failure Detection**: Early warning before drive failures
2. **Capacity Planning**: Prevent future storage crises  
3. **Reduced MTTR**: Faster incident response with real-time visibility
4. **Risk Mitigation**: Monitor fundamental RAID-0 architecture risks
## RKE2: containerd on the data disk

RKE2 keeps containerd's images and container layers in
`/var/lib/rancher/rke2/agent/containerd`, on each node's 100G system disk.
On typhoon, ethos and nexus that store is ~60G of a 100G system disk, on
kosmos 166G of 241G, which leaves each above 80% and pushes the kubelet into DiskPressure (pods evicted; the
registry went down this way on 2026-12-01). Their data disks have terabytes
free.

`playbooks/rke2-containerd-relocate.yml` copies the store to
`/data/rke2/containerd` (kosmos: `/var/lib/longhorn-data/rke2/containerd`) and bind-mounts it back at the original path, so the
RKE2 and Rancher configuration stay untouched. Per node, one at a time:

1. Refuses to start unless losing the node leaves every cluster whole: no
   Valkey primary on the node (see below), all
   nodes Ready, all etcd members ready, no Longhorn volume degraded, every
   replicated workload with a pod on the node (StatefulSets, Postgres, Kafka,
   ...) fully Ready elsewhere, and no CloudNativePG primary on the node
   (promote a replica first: `kubectl cnpg promote <cluster> <instance>`).
2. Copies the store while the node runs (the slow part, no downtime).
3. Cordons the node and moves what can run elsewhere: Deployment pods
   (single-replica ones by `rollout restart`, so their new pod is up first),
   Longhorn share managers (the servers behind RWX volumes), and StatefulSet
   pods nothing stands in for: those without volumes (Tailscale proxies) and
   those of single-replica StatefulSets no operator owns (Overpass, ArcadeDB).
   Their Longhorn volumes follow them. Pods of replicated StatefulSets keep
   their peers' majority and restart in place.
4. Stops rke2, copies the last changes, keeps the original as
   `containerd.pre-relocate`, mounts the copy (fstab, plus a systemd drop-in so
   rke2 never starts without the mount), starts rke2 and waits for Ready.
   About 2 minutes in which the node's remaining pods are down (on typhoon:
   20:11:08 to 20:13:17); Airflow tasks running there are killed and retried.
5. Uncordons, then waits until Longhorn has rebuilt every replica before the
   next node.

If anything in step 4 fails, it puts the original store back, starts rke2 on
it and stops; the node stays cordoned.

```bash
cd ansible
ansible-playbook -i inventories/rke2.ini playbooks/rke2-containerd-relocate.yml -l typhoon -K
# after typhoon looks right, the rest:
ansible-playbook -i inventories/rke2.ini playbooks/rke2-containerd-relocate.yml -K
# a day later, free the ~60G on each system disk:
ansible-playbook -i inventories/rke2.ini playbooks/rke2-containerd-relocate.yml -K --tags cleanup
```

Check a node: `findmnt /var/lib/rancher/rke2/agent/containerd` shows the
`/data` device, and `df -h /` has dropped by the store's size after cleanup.

**Valkey primary.** Valkey fails over with Sentinel since 2026-12-02
(fraios#1856; design in fraios `docs/superpowers/specs/2026-12-02-valkey-sentinel-failover-design.md`).
The client Services follow the pod labelled `valkey.fraios.io/role=primary`.
Stopping the node would cost an unplanned failover (about 7 s without
writes), so the playbook refuses while the primary runs on the node: delete
that pod first (`kubectl delete pod -n keydb <pod>`). Its preStop hook hands
over to a replica in about a second and it returns as a replica. Before
Sentinel, a restarted primary stayed closed until qualified by hand; that
procedure and its scripts are gone.

**Placement after the switch.** Longhorn may recycle a pod whose volume fails
to remount after the restart; if the node is still cordoned, the new pod
lands on another node. The playbook uncordons as soon as the node is Ready.
On 2026-12-02 a manual run uncordoned 3 minutes late and every stateful pod
on ethos and kosmos came back elsewhere. Afterwards check that replicated
workloads run where their manifests want them (e.g. ClickHouse on the
`fraios.io/clickhouse=true` nodes).

**Stale iSCSI sessions.** A containerd restart kills the node's Longhorn
instance-manager, and its engines die without logging out of their iSCSI
sessions. Longhorn then cannot attach those volumes on that node again ("failed
to logout target ... (32 - target likely not connected)"): iscsid keeps
reconnecting to the dead portal and refuses the logout. On 2026-12-02 this held
`valkey-2` off typhoon for 13 minutes; 37 such sessions were left on ethos,
kosmos and typhoon. After a node's switch, run
`scripts/longhorn/clean-stale-iscsi.sh <node>`: it drops the stale sessions by
restarting iscsid with those records set to give up after one retry, and
checks that the live sessions, the node's Longhorn pods and the kernel's I/O
error count are unchanged. If a volume will not attach in the meantime,
cordon the node so its pod lands elsewhere.

kosmos has one 4T NVMe split into a 241G system volume (166G of it
containerd) and a 3.4T volume at `/var/lib/longhorn-data`, so its store goes
there (inventory host vars). tornado's system disk is 1.9T, so it is left
alone.

**Longhorn shares these disks now.** On typhoon, nexus and ethos
(`/data/longhorn`) and kosmos (`/var/lib/longhorn-data`) the Longhorn disk and
containerd sit on one filesystem, and kubelet measures its image filesystem
there: images are garbage-collected above 85% use and pods evicted below 15%
free, so a full Longhorn disk would put the node in DiskPressure again. Each of
those Longhorn disks therefore reserves 15% of its size plus about twice the
containerd store (`storageReserved` on the Longhorn node: typhoon 668Gi,
nexus 654Gi, ethos 382Gi, kosmos 798Gi, set 2026-12-02). Keep the reservation
when resizing or re-adding a disk.

**How this was run.** On 2026-12-01/02 all four nodes were moved with
`scripts/rke2/containerd-relocate.sh`, run as a systemd unit through a
`kubectl debug` node shell because sudo needs a password (usage in the
script's header). The Ansible role performs the same steps but has only been
syntax-checked; run it on one node first.

## Automatic updates

The nodes run Ubuntu's unattended-upgrades every morning (06:00-07:00 UTC).
After a library update, needrestart restarts every service still using the old
version, and until 2026-12-04 that included rke2: typhoon's rke2-agent
restarted 23 times and tornado's rke2-server (an etcd member) 19 times in a
week. Each restart broke the node's Longhorn engine connections: remote
replicas failed and were rebuilt (300 GB over typhoon's 1 GbE link on
2026-12-04, 45 minutes at line rate), engines left stale iSCSI sessions
behind ("Stale iSCSI sessions" above), and two etcd members restarting
together would lose quorum.

`playbooks/rke2-needrestart.yml` installs
`/etc/needrestart/conf.d/90-kubernetes-node.conf`, which tells needrestart
never to restart rke2-server/agent, containerd, kubelet or iscsid. Updates
keep installing; the restarts they need wait for a maintenance window.
`needrestart -b -r l` lists them (`NEEDRESTART-SVC`; `NEEDRESTART-KSTA: 3`
means a newer kernel is installed and needs a reboot). Do those one node at a
time: hand the Valkey primary over if it is on the node, drain, restart or
reboot, uncordon, then run `scripts/longhorn/clean-stale-iscsi.sh <node>`.
