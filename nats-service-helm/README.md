# NATS JetStream — Combined Helm Chart
## cert-manager TLS + Consul Service Registration + Multus/MacVLAN

**Namespace:** `nats-prod`
**MacVLAN NAD:** `macvlan-nats-81-82`

---

## What's included

| Feature | Source |
|---|---|
| JetStream clustering | Base |
| cert-manager TLS (client + cluster route) | nats-updated |
| Consul service registration via init container | nats-jetstream-with-consul |
| Multus/MacVLAN networking | Both |
| RBAC (ServiceAccount, Role, RoleBinding) | nats-jetstream-with-consul |
| fix-routing init container | nats-jetstream-with-consul |
| Stakater Reloader for cert rotation | nats-updated |
| Prometheus metrics exporter | Both |

---

## Prerequisites (apply once before `helm install`)

```bash
# 1. Create namespace
kubectl create namespace nats-prod

# 2. Create Vault token secret (required by cert-manager Issuer)
kubectl create secret generic vault-token \
  --from-literal=token=<YOUR_VAULT_TOKEN> \
  -n nats-prod

# 3. Apply MacVLAN NetworkAttachmentDefinition
kubectl apply -f macvlan-nats.yaml

# 4. Apply cert-manager Issuer + Certificates
kubectl apply -f nats-cert-manager-resources.yaml

# 5. Wait for cert-manager to issue secrets
kubectl get secret nats-tls-hv-secret nats-route-tls-secret -n nats-prod
```

---

## Install

```bash
# Using staging TLS values (consul + cert-manager + macvlan enabled)
helm install nats . -f values-staging-tls.yaml -n nats-prod

# Upgrade
helm upgrade nats . -f values-staging-tls.yaml -n nats-prod
```

---

## Key values (values-staging-tls.yaml)

```yaml
namespace: nats-prod
replicaCount: 3

consul:
  enabled: true
  serviceName: "nats-service"        # MUST equal serviceAccountName
  serviceAccountName: "nats-service" # MUST equal serviceName
  token: "<CONSUL_TOKEN>"
  agentPodIPs:                       # Direct registration — bypasses DNS
    - "10.244.13.112"
    - "10.244.13.80"
    - "10.244.13.84"

tls:
  enabled: true
  secretName: nats-tls-hv-secret
  routeSecretName: nats-route-tls-secret
  reloader:
    enabled: true   # Stakater auto-restarts pods on cert rotation

macvlan:
  enabled: true
  networkName: "macvlan-nats-81-82"
  ipAddresses:
    - "192.168.9.81"
    - "192.168.9.82"
```

---

## Init container order

1. **fix-routing** — removes the spurious default route Multus/MacVLAN adds on `net1`, keeping `eth0` as the cluster gateway.
2. **consul-tag-patcher** *(when consul.enabled)* — waits for `net1` to get its Multus IP, patches pod annotations, then registers the pod directly with Consul agent pod IPs (avoids CoreDNS timeout on the Multus interface).
3. **init-jetstream** — creates `/data/jetstream` with correct permissions.

---

## Consul CRITICAL note

`consul.serviceName` **must equal** `consul.serviceAccountName`. Consul Connect enforces:

> "service account name X doesn't match annotation service name Y"

Both are set to `nats-service` by default.

---

## cert-manager certificates

| Secret | Port | Purpose |
|---|---|---|
| `nats-tls-hv-secret` | 4222, 8080, 8222 | Client, WebSocket, Monitoring TLS |
| `nats-route-tls-secret` | 6222 | Cluster routing mTLS (pod-to-pod) |

Certificates are issued from Vault PKI via `cert-manager` and auto-renewed.
Stakater Reloader watches both secrets and rolls pods automatically on renewal.
