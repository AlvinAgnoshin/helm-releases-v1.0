# MySQL Group Replication HA — Helm Chart

Production-grade MySQL HA for telecom Kubernetes. Built on your existing environment.

---

## Architecture

```
Namespace: mysql-cluster

  mysql-cluster-primary-0        GR primary     1 CPU / 2Gi   net1: macvlan-mysql-primary (LAN)
  mysql-cluster-secondary-0-0    GR secondary   1 CPU / 2Gi   eth0 only
  mysql-cluster-secondary-1-0    GR secondary   1 CPU / 2Gi   eth0 only

  Failover: Group Replication automatic election
            Primary fails → secondaries vote (2/3 majority) → new primary in ~10–15s
            bootstrap.sh detects existing group on restart → joins instead of re-bootstrap

Services:
  mysql-headless          ClusterIP:None    stable pod DNS for GR replication
  mysql-cluster-primary   ClusterIP         :3306 → primary pod
  mysql-cluster-secondary ClusterIP         :3306 → secondaries LB

Consul:
  Primary: connect-inject + consul-tag-patcher → MacVLAN IP in service-meta
  Secondaries: connect-inject only → pod IP registered (no MacVLAN)
```

---

## What changed from your existing chart

| Area | Old | Enhanced |
|---|---|---|
| Multus | All 3 pods get MacVLAN | Primary only — secondaries eth0 only |
| Resources | Single `resources` block | Split `resources.primary` / `resources.secondary` — Guaranteed QoS |
| consul-tag-patcher | All 3 pods | Primary only (secondaries have no MacVLAN IP to register) |
| fix-routing net1 wait | Hard 30×2s wait | Reduced to 15×2s, exits gracefully if net1 absent (secondaries) |
| bootstrap.sh failover | Re-bootstrap on primary restart | Detects existing group → joins instead (prevents split-brain) |
| terminationGracePeriodSeconds | 15s | 30s — gives GR member_expel_timeout (5s) + election time before force-kill |

---

## Existing resources reused

| Resource | Name |
|---|---|
| PVC | `data-mysql-cluster-primary-0` (15Gi) |
| PVC | `data-mysql-cluster-secondary-0-0` (15Gi) |
| PVC | `data-mysql-cluster-secondary-1-0` (15Gi) |
| NAD | `macvlan-mysql-primary` |

---

## Install

```bash
helm uninstall mysql-cluster -n mysql-cluster   # if upgrading

helm install mysql-cluster ./mysql-cluster-helm \
  --namespace mysql-cluster \
  --create-namespace

kubectl get pods -n mysql-cluster -w
```

Expected final state:
```
NAME                             READY   STATUS    RESTARTS   AGE
mysql-cluster-primary-0          2/2     Running   0          3m    ← 2/2 = mysql + envoy
mysql-cluster-secondary-0-0      2/2     Running   0          3m
mysql-cluster-secondary-1-0      2/2     Running   0          3m
```

---

## Verify after install

### All 3 members ONLINE

```bash
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT MEMBER_HOST, MEMBER_STATE, MEMBER_ROLE
      FROM performance_schema.replication_group_members;"
```

Expected:
```
+------------------------------------------------------------------+----------+----------+
| MEMBER_HOST                                                       | STATE    | ROLE     |
+------------------------------------------------------------------+----------+----------+
| mysql-cluster-primary-0.mysql-headless.mysql-cluster...          | ONLINE   | PRIMARY  |
| mysql-cluster-secondary-0-0.mysql-headless.mysql-cluster...      | ONLINE   | SECONDARY|
| mysql-cluster-secondary-1-0.mysql-headless.mysql-cluster...      | ONLINE   | SECONDARY|
+------------------------------------------------------------------+----------+----------+
```

### Consul registration (MacVLAN IP on primary)

```bash
kubectl get pod mysql-cluster-primary-0 -n mysql-cluster \
  -o jsonpath='{.metadata.annotations.consul\.hashicorp\.com/service-meta-multus_ip}'
# → 192.168.9.x  (not "pending")
```

### Write test

```bash
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "CREATE DATABASE IF NOT EXISTS test_db;
      USE test_db;
      CREATE TABLE IF NOT EXISTS t (id INT PRIMARY KEY, val VARCHAR(50));
      INSERT INTO t VALUES (1, 'gr-test') ON DUPLICATE KEY UPDATE val='gr-test';
      SELECT * FROM t;"
```

### Replication verified on secondary

```bash
kubectl exec -n mysql-cluster mysql-cluster-secondary-0-0 -- \
  mysql -uroot -proot \
  -e "SELECT * FROM test_db.t;"
# → Row should exist — replicated from primary
```

---

## Failover Test Procedures

### Test 1 — Primary pod killed (clean graceful)

```bash
# Step 1: identify current GR primary
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT MEMBER_HOST, MEMBER_ROLE FROM performance_schema.replication_group_members;"

# Step 2: write test data
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot -e "INSERT INTO test_db.t VALUES (99,'before-failover') ON DUPLICATE KEY UPDATE val='before-failover';"

# Step 3: kill primary
kubectl delete pod mysql-cluster-primary-0 -n mysql-cluster

# Step 4: wait ~15s, check new GR primary from a secondary
kubectl exec -n mysql-cluster mysql-cluster-secondary-0-0 -- \
  mysql -uroot -proot \
  -e "SELECT MEMBER_HOST, MEMBER_ROLE FROM performance_schema.replication_group_members WHERE MEMBER_ROLE='PRIMARY';"

# Step 5: verify data survived on new primary
kubectl exec -n mysql-cluster mysql-cluster-secondary-0-0 -- \
  mysql -uroot -proot -e "SELECT * FROM test_db.t WHERE id=99;"
# → before-failover

# Step 6: old primary pod restarts, bootstrap.sh detects existing group,
#         joins as secondary (does NOT re-bootstrap)
kubectl get pod mysql-cluster-primary-0 -n mysql-cluster -w
# Eventually: 2/2 Running
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT MEMBER_HOST, MEMBER_STATE, MEMBER_ROLE FROM performance_schema.replication_group_members;"
```

### Test 2 — Force kill (hard crash simulation)

```bash
kubectl delete pod mysql-cluster-primary-0 -n mysql-cluster --force --grace-period=0

# GR member_expel_timeout=5s → election starts → new primary in ~10–15s
sleep 15
kubectl exec -n mysql-cluster mysql-cluster-secondary-0-0 -- \
  mysql -uroot -proot \
  -e "SELECT MEMBER_HOST, MEMBER_ROLE FROM performance_schema.replication_group_members WHERE MEMBER_ROLE='PRIMARY';"
```

### Test 3 — Secondary failure (must NOT trigger primary change)

```bash
kubectl delete pod mysql-cluster-secondary-0-0 -n mysql-cluster

# Primary must remain the same
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT MEMBER_HOST, MEMBER_ROLE FROM performance_schema.replication_group_members;"
# → primary unchanged, 2 members ONLINE

# Secondary restarts, rejoins automatically
kubectl get pod mysql-cluster-secondary-0-0 -n mysql-cluster -w
```

### Test 4 — Both secondaries killed (primary cannot form majority, goes read-only)

```bash
kubectl delete pod mysql-cluster-secondary-0-0 mysql-cluster-secondary-1-0 -n mysql-cluster

# GR loses majority (1/3) — primary goes to ERROR/read-only
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_HOST LIKE 'mysql-cluster-primary%';"
# → ERROR (expected — no majority)

# Secondaries restart, reconnect, majority restored, primary goes ONLINE
kubectl get pods -n mysql-cluster -w
```

### Test 5 — Check GR auto-rejoin after network blip

```bash
# After any member recovers, verify all 3 back ONLINE
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT MEMBER_HOST, MEMBER_STATE, MEMBER_ROLE FROM performance_schema.replication_group_members;"
# → All 3 ONLINE

# Verify group_replication_autorejoin_tries=3 in effect
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SHOW VARIABLES LIKE 'group_replication_autorejoin_tries';"
# → 3
```

---

## Monitoring Cheatsheet

```bash
# Full GR member table
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT * FROM performance_schema.replication_group_members\G"

# Current primary
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT @@hostname, @@server_id;
      SELECT MEMBER_HOST, MEMBER_ROLE FROM performance_schema.replication_group_members
      WHERE MEMBER_ROLE='PRIMARY';"

# Replication lag
kubectl exec -n mysql-cluster mysql-cluster-secondary-0-0 -- \
  mysql -uroot -proot \
  -e "SELECT * FROM performance_schema.replication_group_member_stats\G" | grep -E "COUNT_TRANSACTIONS|MEMBER_ID"

# Check all GR system variables
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SHOW VARIABLES LIKE 'group_replication%';"
```

---

## Troubleshooting

**Pods stuck at Init:0/1 — fix-routing waiting for net1**
```bash
kubectl logs mysql-cluster-primary-0 -n mysql-cluster -c fix-routing
# For secondaries: net1 absent = normal. fix-routing waits 30s then proceeds.
```

**GR member in ERROR state after restart**
```bash
kubectl exec -n mysql-cluster mysql-cluster-primary-0 -- \
  mysql -uroot -proot \
  -e "SELECT * FROM performance_schema.replication_group_members\G"
# Check MEMBER_STATE. ERROR usually means auto-rejoin failed (group recovered without it).
# Fix: restart the pod — bootstrap.sh will detect existing group and rejoin.
kubectl delete pod <pod-name> -n mysql-cluster
```

**Consul shows 'pending' MacVLAN IP**
```bash
kubectl logs mysql-cluster-primary-0 -n mysql-cluster -c consul-tag-patcher
# Look for "PATCH OK" — if PATCH failed check RBAC:
kubectl auth can-i patch pods -n mysql-cluster \
  --as=system:serviceaccount:mysql-cluster:mysql-service
```

**Split-brain prevention**
bootstrap.sh checks `group_size()` before bootstrapping. If online members > 0,
it joins instead of bootstrapping. This prevents two pods from each creating
a separate GR group. If split-brain is suspected:
```bash
# Check all pods see the same group UUID
for pod in mysql-cluster-primary-0 mysql-cluster-secondary-0-0 mysql-cluster-secondary-1-0; do
  echo -n "$pod: "
  kubectl exec -n mysql-cluster $pod -- \
    mysql -uroot -proot -N \
    -e "SELECT group_replication_group_name FROM performance_schema.global_variables
        WHERE variable_name='group_replication_group_name';" 2>/dev/null
done
```
