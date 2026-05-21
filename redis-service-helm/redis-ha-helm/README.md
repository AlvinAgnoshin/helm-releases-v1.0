# Redis HA Sentinel — Helm Chart

Production-grade Redis HA for telecom Kubernetes. Built on your existing environment.

---

## What this chart deploys

```
Namespace: redis

  redis-primary-0         Redis master        2 CPU / 512Mi   net1: macvlan-redis-primary
  redis-replica-1-0       Redis replica       1 CPU / 512Mi   net1: macvlan-redis-replica1
  redis-replica-2-0       Redis replica       1 CPU / 512Mi   net1: macvlan-redis-replica2
  redis-sentinel-0        Sentinel            100m / 500Mi    eth0 only
  redis-sentinel-1        Sentinel            100m / 500Mi    eth0 only
  redis-sentinel-2        Sentinel            100m / 500Mi    eth0 only

Services:
  redis-headless          ClusterIP:None      per-pod stable DNS
  redis-primary           ClusterIP           :6379 → primary only
  redis-replica           ClusterIP           :6379 → replicas LB
  redis-sentinel          ClusterIP           :26379 → sentinels
```

---

## What was enhanced from your existing chart

| Area | Old | Enhanced |
|---|---|---|
| Resources | Single `resources.redis` block | Split `resources.primary` (2 CPU) / `resources.replica` (1 CPU) / `resources.sentinel` (500Mi) |
| Pub/Sub keepalive | Not set | `tcp-keepalive 30` + `client-output-buffer-limit pubsub 64mb 32mb 60` |
| Keyspace notifications | redis.conf only | redis.conf + `CONFIG SET` postStart hook on all 3 data pods |
| Primary preStop | Not present | `sleep 8` before SHUTDOWN — gives Sentinel downAfterMs=5000 time to start election cleanly |
| Sentinel quorum | 2 | 2 (unchanged — correct for 3 sentinels) |
| Sentinel startup | `podManagementPolicy` not set | `Parallel` — all 3 sentinels start together, faster quorum formation |
| Consul cleanup job | Hardcoded static IDs | Dynamically lists running instances from Consul catalog first, then deregisters |
| ACL comment | Incomplete | Full explanation of why aclfile + requirepass cannot coexist |
| fixRouting comment | Basic | Full explanation of why policy routing table 100 is needed for kubelet probe asymmetry |

---

## Existing resources reused (do NOT delete before install)

| Resource | Name | Details |
|---|---|---|
| PVC | `data-redis-primary-0` | 15Gi longhorn-redis — bound automatically |
| PVC | `data-redis-replica-1-0` | 10Gi longhorn-redis — bound automatically |
| PVC | `data-redis-replica-2-0` | 10Gi longhorn-redis — bound automatically |
| NAD | `macvlan-redis-primary` | Used by redis-primary-0 |
| NAD | `macvlan-redis-replica1` | Used by redis-replica-1-0 |
| NAD | `macvlan-redis-replica2` | Used by redis-replica-2-0 |

---

## Install / Upgrade

```bash
# Uninstall existing release first
helm uninstall redis-ha -n redis

# Wait for pods to terminate
kubectl get pods -n redis -w

# Install new chart (PVCs and NADs are preserved)
helm install redis-ha ./redis-ha-helm \
  --namespace redis \
  --create-namespace

# Watch pods come up
kubectl get pods -n redis -w
```

Expected final state:
```
NAME                READY   STATUS    RESTARTS   AGE
redis-primary-0     2/2     Running   0          2m    ← 2/2 = redis + envoy
redis-replica-1-0   2/2     Running   0          2m
redis-replica-2-0   2/2     Running   0          2m
redis-sentinel-0    1/1     Running   0          2m
redis-sentinel-1    1/1     Running   0          2m
redis-sentinel-2    1/1     Running   0          2m
```

> Data pods show `2/2` because Consul Connect injects an Envoy sidecar container.

---

## Verify after install

### 1. Replication healthy

```bash
kubectl exec -n redis redis-primary-0 -- \
  redis-cli --user admin -a "Admin@123" --no-auth-warning INFO replication
```

Expected:
```
role:master
connected_slaves:2
slave0:ip=<r1-ip>,port=6379,state=online,offset=...,lag=0
slave1:ip=<r2-ip>,port=6379,state=online,offset=...,lag=0
```

### 2. Keyspace notifications active

```bash
kubectl exec -n redis redis-primary-0 -- \
  redis-cli --user admin -a "Admin@123" --no-auth-warning \
  CONFIG GET notify-keyspace-events
# → "Exg$Klt"
```

### 3. Pub/Sub ping/pong keepalive

```bash
kubectl exec -n redis redis-primary-0 -- \
  redis-cli --user admin -a "Admin@123" --no-auth-warning \
  CONFIG GET tcp-keepalive
# → "30"
```

### 4. Pub/Sub live test

```bash
# Terminal 1 — subscribe to keyevent channel
kubectl exec -it -n redis redis-primary-0 -- \
  redis-cli --user admin -a "Admin@123" --no-auth-warning \
  SUBSCRIBE __keyevent@0__:set

# Terminal 2 — set a key
kubectl exec -n redis redis-primary-0 -- \
  redis-cli --user admin -a "Admin@123" --no-auth-warning \
  SET telecom:session:001 "active"

# Terminal 1 should print:
# 1) "message"
# 2) "__keyevent@0__:set"
# 3) "telecom:session:001"
```

### 5. Consul registration (Multus IP not "pending")

```bash
# Should show real Multus IP, not "pending"
kubectl get pod redis-primary-0 -n redis \
  -o jsonpath='{.metadata.annotations.consul\.hashicorp\.com/service-meta-multus_ip}'
echo

kubectl get pod redis-replica-1-0 -n redis \
  -o jsonpath='{.metadata.annotations.consul\.hashicorp\.com/service-meta-multus_ip}'
echo
```

### 6. Sentinel sees all nodes

```bash
kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL masters

kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL replicas mymaster

kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL sentinels mymaster
# → Should list 2 other sentinels
```

---

## Failover Test Procedures

### Test 1 — Clean primary pod kill (graceful)

```bash
# Step 1: write test data
kubectl exec -n redis redis-primary-0 -- \
  redis-cli --user admin -a "Admin@123" --no-auth-warning \
  SET failover:test "before"

# Step 2: note current master
kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster

# Step 3: kill primary (preStop hook sleeps 8s first → Sentinel detects → election)
kubectl delete pod redis-primary-0 -n redis

# Step 4: within ~10–15s, check new master (IP will be a replica)
kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster

# Step 5: verify data survived on new master
MASTER_IP=$(kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster | sed -n '1p')
kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -h "$MASTER_IP" --user admin -a "Admin@123" --no-auth-warning \
  GET failover:test
# → "before"

# Step 6: confirm all 3 sentinels agree on same master
for i in 0 1 2; do
  echo -n "sentinel-$i: "
  kubectl exec -n redis redis-sentinel-$i -- \
    redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster | paste - -
done
```

### Test 2 — Force kill (hard crash simulation)

```bash
kubectl delete pod redis-primary-0 -n redis --force --grace-period=0

# Sentinel downAfterMs=5000 → detects after 5s → election starts → completes in ~10s
sleep 15
kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster
```

### Test 3 — Replica failure (must NOT trigger failover)

```bash
kubectl delete pod redis-replica-1-0 -n redis

# Primary must remain unchanged
kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster

# Replica restarts via StatefulSet, resyncs automatically
kubectl get pod redis-replica-1-0 -n redis -w
# → Running again in ~30s
```

### Test 4 — Sentinel minority (1 of 3 survives, quorum=2 → no failover)

```bash
# Kill 2 sentinels — only 1 remains (below quorum)
kubectl delete pod redis-sentinel-0 redis-sentinel-1 -n redis

# Primary is still writable (no failover without quorum)
kubectl exec -n redis redis-primary-0 -- \
  redis-cli --user admin -a "Admin@123" --no-auth-warning PING
# → PONG

# Now kill primary — no failover should happen (1 sentinel < quorum 2)
kubectl delete pod redis-primary-0 -n redis

# Sentinels restart via StatefulSet, quorum restored, failover completes
kubectl get pods -n redis -w
```

### Test 5 — Keyspace notifications survive failover

```bash
# After failover, on new master:
MASTER_IP=$(kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster | sed -n '1p')

kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -h "$MASTER_IP" --user admin -a "Admin@123" --no-auth-warning \
  CONFIG GET notify-keyspace-events
# → "Exg$Klt"  (set via redis.conf — active on new master from cold start)
```

---

## Troubleshooting

**Consul annotation still "pending" after pod starts**
```bash
kubectl logs redis-primary-0 -n redis -c consul-tag-patcher
# Look for "PATCH OK" or "PATCH failed"
# Common cause: RBAC — SA cannot patch pods
kubectl auth can-i patch pods -n redis --as=system:serviceaccount:redis:redis-service
# → yes (if not, check rbac.yaml applied correctly)
```

**Sentinel cannot reach primary**
```bash
kubectl logs redis-sentinel-0 -n redis
# Common cause: fix-routes init container failed (net1 timing)
kubectl logs redis-sentinel-0 -n redis -c fix-routes
# Verify primary DNS resolves from sentinel pod
kubectl exec -n redis redis-sentinel-0 -- \
  nslookup redis-primary-0.redis-headless.redis.svc.cluster.local
```

**Replicas not syncing (master_link_status: down)**
```bash
kubectl exec -n redis redis-replica-1-0 -- \
  redis-cli --user admin -a "Admin@123" --no-auth-warning INFO replication
# Check: master_host, master_port, master_link_status, master_last_io_seconds_ago
```

**Failover not completing**
```bash
kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL masters
# Check: flags field — "master" is normal, "s_down,o_down,master" means election in progress
# Check num-other-sentinels: must be 2 for quorum to work
```

**notify-keyspace-events reverted after CONFIG REWRITE**
```bash
# Manually reapply on current master:
MASTER_IP=$(kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster | sed -n '1p')
kubectl exec -n redis redis-sentinel-0 -- \
  redis-cli -h "$MASTER_IP" --user admin -a "Admin@123" --no-auth-warning \
  CONFIG SET notify-keyspace-events 'Exg$Klt'
```

---

## Key values to change

| Key | Current | Notes |
|---|---|---|
| `auth.password` | `Admin@123` | Change before production |
| `sentinel.downAfterMs` | `5000` | Increase if false positives in busy cluster |
| `sentinel.failoverTimeout` | `10000` | Increase if replicas are slow to promote |
| `redis.maxmemory` | `200mb` | Increase for larger datasets |
| `resources.primary.limits.cpu` | `2000m` | 2 CPU — adjust per node capacity |
| `resources.replica.limits.cpu` | `1000m` | 1 CPU each |
| `resources.sentinel.limits.memory` | `500Mi` | Sentinels need <100Mi typically |
| `probes.enabled` | `false` | Enable after validation |
