# Changelog

## v1.2.0 — Shared-pool Multus NADs (bug fix for sbc-core-1 FailedCreatePodSandBox)

### Bug Fixed
**sbc-core-1 stuck in `FailedCreatePodSandBox` with "Could not allocate IP in range: 192.168.9.60"**

Root cause: v1.1 created per-pod NADs (`macvlan-sbc-core-private-pod0`,
`macvlan-sbc-core-private-pod1`) and used a `network-selector` init container to
patch `k8s.v1.cni.cncf.io/networks` on each pod at startup. This is fundamentally
broken. Multus reads the annotation at **pod-sandbox creation time**, before any init
container runs. The StatefulSet pod template only holds one static annotation, so
every pod started with pod-0's NAD. `sbc-core-0` got `192.168.9.60` and succeeded.
`sbc-core-1` then tried to allocate the same IP from the same NAD — already taken →
`FailedCreatePodSandBox`, retrying endlessly.

### Solution
Replace per-pod NADs with **shared-pool NADs**:

- **One private NAD** (`macvlan-sbc-core-private`) covering the full IP pool
  (`rangeStart: 192.168.9.60`, `rangeEnd: 192.168.9.61`)
- **One public NAD** per slot if any pod has `publicInterface.enabled: true`
- **Whereabouts IPAM** allocates a unique IP per pod from the pool automatically
  — no patching required, no race condition

The `k8s.v1.cni.cncf.io/networks` annotation in the StatefulSet pod template is
now static and **identical for every pod**. Multus reads it correctly at sandbox
creation time and Whereabouts hands `192.168.9.60` to `sbc-core-0` and
`192.168.9.61` to `sbc-core-1`.

### Changes
| File | Change |
|------|--------|
| `templates/network-attachment-definitions.yaml` | Rewritten: one shared NAD per role, IPAM range spans all pods |
| `templates/_helpers.tpl` | `multus.nadNetworkAnnotation` (shared, replaces `multus.nadNetworkAnnotationForPod`); `multus.ordinalPrivPubMap` |
| `templates/statefulset.yaml` | Removed `network-selector` init container; static shared annotation |
| `values-staging.yaml` | Unchanged — per-pod `ipam:` blocks still used to define the pool bounds |

### Init container count
| v1.1 | v1.2 |
|------|------|
| network-selector | ~~removed~~ |
| fix-routing | fix-routing |
| consul-tag-patcher | consul-tag-patcher |
| wait-for-network | wait-for-network |
| consul-connect-inject-init | consul-connect-inject-init |

**4 init containers** instead of 5. Pod startup is faster and more reliable.

---

## v1.1.0 — Per-pod Multus NADs with ordinal injection
(see previous CHANGELOG)
