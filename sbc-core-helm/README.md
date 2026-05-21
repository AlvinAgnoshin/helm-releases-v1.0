# sbc-core — Dynamic Multus Multi-Interface Setup

This Helm chart dynamically generates NetworkAttachmentDefinitions (NADs) and
wires them into the pod based on two counts declared in `values-staging.yaml`.
No manual NAD files are needed — everything is rendered at `helm install/upgrade` time.

---

## How It Works

### Values that drive everything

```yaml
multus:
  publicInterfaceCount: 2          # how many public NICs
  publicInterfaceNamePrefix: macvlan-sbc-core-public

  privateInterfaceCount: 2         # how many private NICs
  privateInterfaceNamePrefix: macvlan-sbc-core-private

  masterInterface: ens34

  ipam:
    public:
      - rangeStart: "192.168.9.60"   # public NIC 1
        rangeEnd:   "192.168.9.60"
        range:      "192.168.9.0/24"
        gateway:    "192.168.9.1"
      - rangeStart: "192.168.9.61"   # public NIC 2
        rangeEnd:   "192.168.9.61"
        range:      "192.168.9.0/24"
        gateway:    "192.168.9.1"
    private:
      - rangeStart: "192.168.9.62"   # private NIC 1
        rangeEnd:   "192.168.9.62"
        range:      "192.168.9.0/24"
        gateway:    "192.168.9.1"
      - rangeStart: "192.168.9.63"   # private NIC 2
        rangeEnd:   "192.168.9.63"
        range:      "192.168.9.0/24"
        gateway:    "192.168.9.1"
```

### NAD naming rule

| Index | Generated NAD name |
|---|---|
| public 1  | `macvlan-sbc-core-public`   (no suffix on index 1) |
| public 2  | `macvlan-sbc-core-public-2` |
| public N  | `macvlan-sbc-core-public-N` |
| private 1 | `macvlan-sbc-core-private` |
| private 2 | `macvlan-sbc-core-private-2` |
| private N | `macvlan-sbc-core-private-N` |

### Pod interface assignment

Multus attaches NICs in the order they appear in the `k8s.v1.cni.cncf.io/networks`
annotation. Public NADs are listed first, private NADs second:

| Interface | Role | Source NAD |
|---|---|---|
| net1 | public 1  | `macvlan-sbc-core-public` |
| net2 | public 2  | `macvlan-sbc-core-public-2` |
| net3 | private 1 | `macvlan-sbc-core-private` |
| net4 | private 2 | `macvlan-sbc-core-private-2` |

### Variables available in startup.sh

| Variable | Example (2 pub / 2 priv) |
|---|---|
| `PUBLIC_MULTUS_IP_1` | `192.168.9.60` (net1) |
| `PUBLIC_MULTUS_IP_2` | `192.168.9.61` (net2) |
| `PUBLIC_MULTUS_IP`   | `192.168.9.60` (shorthand alias for index 1) |
| `PRIVATE_MULTUS_IP_1`| `192.168.9.62` (net3) |
| `PRIVATE_MULTUS_IP_2`| `192.168.9.63` (net4) |
| `PRIVATE_MULTUS_IP`  | `192.168.9.62` (shorthand alias for index 1) |

### Placeholders in kamailio.cfg.template

| Placeholder | Replaced with |
|---|---|
| `PUBLIC_MULTUS_IP_1_PLACEHOLDER` | public IP 1 |
| `PUBLIC_MULTUS_IP_2_PLACEHOLDER` | public IP 2 |
| `PUBLIC_MULTUS_IP_PLACEHOLDER`   | public IP 1 (shorthand) |
| `PRIVATE_MULTUS_IP_1_PLACEHOLDER`| private IP 1 |
| `PRIVATE_MULTUS_IP_2_PLACEHOLDER`| private IP 2 |
| `PRIVATE_MULTUS_IP_PLACEHOLDER`  | private IP 1 (shorthand) |
| `DB_HOST_PLACEHOLDER` .. `DB_PASSWORD_PLACEHOLDER` | from Consul KV |
| `NATS_URL_PLACEHOLDER` | assembled from Consul KV fields |
| `DMQ_PEERS_PLACEHOLDER` | `sip:<peer>:5062;sip:<peer2>:5062` |

---

## Files Changed vs Previous Version

| File | What changed |
|---|---|
| `values-staging.yaml` | `multus` block: `publicInterfaceCount`, `privateInterfaceCount`, `publicInterfaceNamePrefix`, `privateInterfaceNamePrefix`, `masterInterface`, `ipam.public[]`, `ipam.private[]` |
| `templates/network-attachment-definitions.yaml` | **New file** — loops over `ipam.public` and `ipam.private` to emit one NAD per entry |
| `templates/statefulset.yaml` | Network annotation built by `multus.nadNetworkAnnotation` helper; per-interface placeholder annotations; `PUBLIC_INTERFACE_COUNT` + `PRIVATE_INTERFACE_COUNT` env vars injected |
| `templates/_helpers.tpl` | `multus.nadNetworkAnnotation` helper (builds annotation string); `multus.totalInterfaceCount` helper; `sbc.fixRouting` loops over `net1..netN`; `sbc.consulTagPatcher` resolves all interfaces and writes per-index annotations |
| `configs/startup.sh` | Reads `PUBLIC_INTERFACE_COUNT` / `PRIVATE_INTERFACE_COUNT`; loops to detect all IPs; performs indexed `sed` substitutions |

---

## Deployment

### 1. Edit values for your interface count

Open `values-staging.yaml` and set the counts and IPAM entries. The IPAM list
lengths must match the counts:

```yaml
multus:
  publicInterfaceCount: 1    # change to 2 and add a second ipam.public entry
  privateInterfaceCount: 1   # change to 2 and add a second ipam.private entry
```

### 2. Deploy (NADs are generated automatically)

```bash
helm upgrade --install kamailio ./sbc-core-kamailio-consul \
  -f sbc-core-kamailio-consul/values-staging.yaml \
  -n kamailio
```

This single command generates and applies the NADs and deploys the StatefulSet.

### 3. Verify NADs were created

```bash
kubectl get net-attach-def -n kamailio
```

Expected for count 1/1:
```
NAME                        AGE
macvlan-sbc-core-public     Xs
macvlan-sbc-core-private    Xs
```

Expected for count 2/2:
```
NAME                          AGE
macvlan-sbc-core-public       Xs
macvlan-sbc-core-public-2     Xs
macvlan-sbc-core-private      Xs
macvlan-sbc-core-private-2    Xs
```

### 4. Verify pod interfaces

```bash
kubectl exec -n kamailio sbc-core-0 -c kamailio -- ip addr show
```

All interfaces net1..netN should be present with their assigned IPs.

### 5. Verify Consul annotations

```bash
kubectl get pod sbc-core-0 -n kamailio \
  -o jsonpath='{.metadata.annotations}' | python3 -m json.tool \
  | grep multus
```

---

## Troubleshooting

**Pod stuck in init — fix-routing waiting for netN**

A NAD is missing or the IPAM range is exhausted (stale whereabouts lease).
```bash
kubectl get net-attach-def -n kamailio
kubectl logs sbc-core-0 -n kamailio -c fix-routing
```

**consul-dataplane stuck at 1/2**

Asymmetric routing — SYN-ACK exits via net1 instead of eth0. The `fix-routing`
init container handles this. Check its logs to confirm it ran cleanly:
```bash
kubectl logs sbc-core-0 -n kamailio -c fix-routing
```

**startup.sh: netN did not get an IP within 60s**

Check that `publicInterfaceCount` / `privateInterfaceCount` in values matches
the number of entries in `ipam.public` / `ipam.private`. A mismatch means the
StatefulSet will inject a count that does not match the number of NADs actually
attached to the pod.

**Consul service-meta shows pending**

The `consul-tag-patcher` PATCH failed. Check ServiceAccount permissions and logs:
```bash
kubectl logs sbc-core-0 -n kamailio -c consul-tag-patcher
```

The ServiceAccount `sbc-core` needs `patch` on `pods` in the `kamailio` namespace.
