{{/*
Chart name
*/}}
{{- define "mysql.name" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Namespace
*/}}
{{- define "mysql.namespace" -}}
{{- .Values.namespace | default .Release.Namespace }}
{{- end }}

{{/*
Headless service name
*/}}
{{- define "mysql.headlessSvc" -}}
{{- printf "mysql-headless" }}
{{- end }}

{{/*
Primary pod FQDN — used by secondaries to connect and by GR seeds
*/}}
{{- define "mysql.primaryFQDN" -}}
{{- printf "mysql-cluster-primary-0.%s.%s.svc.cluster.local" (include "mysql.headlessSvc" .) (include "mysql.namespace" .) }}
{{- end }}

{{/*
Group Replication seeds — all three pods
*/}}
{{- define "mysql.grSeeds" -}}
{{- $svc := include "mysql.headlessSvc" . -}}
{{- $ns  := include "mysql.namespace" . -}}
{{- $p   := .Values.groupReplication.groupPort | toString -}}
{{- printf "mysql-cluster-primary-0.%s.%s.svc.cluster.local:%s,mysql-cluster-secondary-0-0.%s.%s.svc.cluster.local:%s,mysql-cluster-secondary-1-0.%s.%s.svc.cluster.local:%s" $svc $ns $p $svc $ns $p $svc $ns $p }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "mysql.labels" -}}
app.kubernetes.io/name: mysql-cluster
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
═══════════════════════════════════════════════════════════════════════════════
fix-routing init container
═══════════════════════════════════════════════════════════════════════════════
MacVLAN (net1) IPAM adds a default route via 192.168.x.1 on net1, hijacking
ALL cluster traffic — DNS, K8s API, Consul server, Envoy readiness probe.

This MUST run before consul-connect-inject-init (which runs after all
initContainers) so Envoy can reach consul-server.consul.svc over eth0.

Fixes applied:
  1. Wait for net1 to be up
  2. Detect eth0 gateway (Calico 169.254.1.1 fallback supported)
  3. Remove ALL default routes not via eth0 (gateway-via AND dev-only forms)
  4. Add pod CIDR (10.244.0.0/16) + service CIDR (10.96.0.0/12) via eth0
  5. Policy routing table 100: packets FROM eth0-IP reply via eth0
     → fixes Envoy readiness probe asymmetric-routing bug (pod stuck 1/2)
     → kubelet probes pod-IP, SYN arrives eth0, SYN-ACK would leave via net1
       with wrong src IP → kubelet drops it → i/o timeout → pod stays 1/2

NOTE: net1 default route (192.168.x.1) is intentionally REMOVED here.
MySQL clients connect via ClusterIP services (10.96.x.x) — they do NOT
need the MacVLAN default route. GR replication uses headless DNS (pod FQDNs
via eth0/CoreDNS). MacVLAN IPs are only for Consul metadata lookups.
*/}}
{{- define "mysql.fixRouting" -}}
- name: fix-routing
  image: alpine:3.19
  imagePullPolicy: IfNotPresent
  securityContext:
    privileged: true
    capabilities:
      add: ["NET_ADMIN"]
  command:
    - /bin/sh
    - -c
    - |
      echo "[fix-routing] Waiting for net1..."
      for i in $(seq 1 30); do
        ip link show net1 2>/dev/null | grep -q "net1" && \
          echo "[fix-routing] net1 up on attempt $i" && break
        echo "[fix-routing] $i/30 waiting..."; sleep 2
      done

      ETH0_IP=$(ip -4 addr show eth0 | awk '/inet /{print $2}' | cut -d/ -f1)
      echo "[fix-routing] eth0 IP: ${ETH0_IP}"

      # Detect eth0 gateway — explicit, then Calico link-local, then table fallback
      ETH0_GW=$(ip route show dev eth0 | awk '/^default/{print $3; exit}')
      if [ -z "$ETH0_GW" ]; then
        ip neigh show dev eth0 2>/dev/null | grep -q "169.254.1.1" && \
          ETH0_GW="169.254.1.1" && echo "[fix-routing] Calico GW"
      fi
      if [ -z "$ETH0_GW" ]; then
        ETH0_GW=$(ip route show | awk '/^default/{print $3; exit}')
        echo "[fix-routing] table fallback GW: ${ETH0_GW:-none}"
      fi
      if [ -z "$ETH0_GW" ]; then
        echo "[fix-routing] WARNING: no gateway — skipping route fix"; exit 0
      fi
      echo "[fix-routing] Using GW: ${ETH0_GW}"

      # Detect net1 gateway (MacVLAN)
      NET1_GW=$(ip route show dev net1 | grep default | head -1 | awk '{print $3}')
      echo "[fix-routing] net1 gateway: ${NET1_GW:-none}"

      echo "[fix-routing] === ROUTES BEFORE ==="
      ip route show

      # ── Cluster CIDRs in MAIN TABLE via eth0 ─────────────────────────────
      # consul-connect-inject-init + Envoy need consul-server (10.96.x.x) and K8s API
      ip route add 10.244.0.0/16 via $ETH0_GW dev eth0 2>/dev/null \
        && echo "[fix-routing] pod CIDR added" || echo "[fix-routing] pod CIDR exists"
      ip route add 10.96.0.0/12 via $ETH0_GW dev eth0 2>/dev/null \
        && echo "[fix-routing] svc CIDR added" || echo "[fix-routing] svc CIDR exists"

      # ── TABLE 100: source routing for Envoy probe fix ─────────────────────
      # Kubelet probes eth0-IP:20000. SYN arrives on eth0.
      # Without this, SYN-ACK exits via net1 -> pod stuck at 1/2.
      ip route add default        via $ETH0_GW dev eth0 table 100 2>/dev/null || true
      ip route add 10.244.0.0/16  via $ETH0_GW dev eth0 table 100 2>/dev/null || true
      ip route add 10.96.0.0/12   via $ETH0_GW dev eth0 table 100 2>/dev/null || true
      ip rule  add from "$ETH0_IP" lookup 100 priority 100 2>/dev/null || true
      echo "[fix-routing] table 100: from $ETH0_IP -> eth0 (Envoy probe fix)"

      # ── TABLE 200: MacVLAN reply traffic via net1 ─────────────────────────
      # MySQL (3306) and GR XCOM (33061) bind to the MacVLAN IP (192.168.x.x).
      # External clients on 192.168.9.0/24 (including FreeSWITCH) connect here.
      # Reply packets MUST exit via net1 with the correct source IP.
      # Without table 200: replies exit via eth0 (wrong source IP) -> TCP RST
      # -> client sees connection drop / ping timeouts -> unstable reachability.
      if [ -n "$NET1_GW" ]; then
        ip route add default         via $NET1_GW dev net1 table 200 2>/dev/null || true
        ip route add 192.168.9.0/24  dev net1 scope link   table 200 2>/dev/null || true
        ip rule  add from 192.168.9.0/24 lookup 200 priority 200 2>/dev/null || true
        ip rule  add to   192.168.9.0/24 lookup 200 priority 201 2>/dev/null || true
        echo "[fix-routing] table 200: MacVLAN 192.168.9.0/24 locked to net1 ($NET1_GW)"
      else
        echo "[fix-routing] WARNING: NET1_GW not found — table 200 skipped"
      fi

      # ── Remove net1 default from MAIN TABLE ──────────────────────────────
      # CRITICAL: direct call — NOT inside a while/pipe/subshell.
      # A subshell (while read) loses the route del because the change
      # happens in a child process and is discarded on pipe exit.
      if [ -n "$NET1_GW" ]; then
        ip route del default via ${NET1_GW} dev net1 2>/dev/null \
          && echo "[fix-routing] removed net1 default from main table" \
          || echo "[fix-routing] net1 default already gone"
      fi

      echo "[fix-routing] === ROUTES AFTER ==="
      ip route show
      echo "--- ip rules ---"
      ip rule show
      echo "[fix-routing] Done"
{{- end }}

{{/*
═══════════════════════════════════════════════════════════════════════════════
consul-tag-patcher init container
═══════════════════════════════════════════════════════════════════════════════
Detects the live MacVLAN IP from net1 and patches pod annotations so
Consul Connect (connect-inject: true) registers the correct service metadata.

KEY DESIGN — identical to Kamailio sbc.consulTagPatcher:
  • connect-inject: true  → Consul injects Envoy. Health checks run over
    eth0 (pod IP) — stable regardless of MacVLAN topology. No TTL hack.
  • transparent-proxy: false → MySQL TCP ports bypass Envoy entirely.
  • NO direct HTTP API registration, NO agentPodIPs list.
    Consul Connect owns the full service lifecycle automatically.
  • consul.hashicorp.com/service-meta-* annotations are NOT intercepted
    by the connect-inject webhook — they always reach Consul.

WHAT IS AND IS NOT written to Consul:
  ✓  multus_ip  (192.168.x.x)   → service-meta (used by routing lookups)
  ✓  zone, multus_name, role     → service-meta
  ✗  POD_IP (10.244.x.x)        → NOT in any Consul field
     Pod IP is collected only for K8s annotation log and safety guard.

Args: .nadName .port .role .ctx
*/}}
{{- define "mysql.consulTagPatcher" -}}
{{- $nadName := .nadName -}}
{{- $port    := .port    -}}
{{- $role    := .role    -}}
{{- $ctx     := .ctx     -}}
- name: consul-tag-patcher
  image: python:3.12-alpine
  imagePullPolicy: IfNotPresent
  env:
    - name: POD_NAME
      valueFrom:
        fieldRef:
          fieldPath: metadata.name
    - name: POD_NAMESPACE
      valueFrom:
        fieldRef:
          fieldPath: metadata.namespace
    - name: POD_IP
      valueFrom:
        fieldRef:
          fieldPath: status.podIP
    - name: MULTUS_NETWORK_NAME
      value: {{ $nadName | quote }}
    - name: CONSUL_SERVICE_NAME
      value: {{ $ctx.Values.consul.connectService | quote }}
    - name: POD_PORT
      value: {{ $port | quote }}
    - name: POD_ROLE
      value: {{ $role | quote }}
    - name: ZONE
      value: {{ $ctx.Values.consul.zone | quote }}
  command:
    - python3
    - -u
    - -c
    - |
      import fcntl, json, os, socket, ssl, struct, sys, time, urllib.request, urllib.error

      def log(msg): print("[tag-patcher] " + str(msg), flush=True)

      def iface_ip(iface):
          """Read IPv4 address via SIOCGIFADDR ioctl — no DNS, no API."""
          try:
              s      = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
              packed = struct.pack("256s", iface[:15].encode())
              info   = fcntl.ioctl(s.fileno(), 0x8915, packed)
              s.close()
              return socket.inet_ntoa(info[20:24])
          except Exception as e:
              log("ioctl failed for " + iface + ": " + str(e))
              return None

      # ── Env ───────────────────────────────────────────────────────────────
      NETNAME  = os.environ["MULTUS_NETWORK_NAME"]
      SVC_NAME = os.environ["CONSUL_SERVICE_NAME"]
      POD_PORT = os.environ.get("POD_PORT", "3306")
      POD_ROLE = os.environ.get("POD_ROLE", "unknown")
      ZONE     = os.environ.get("ZONE", "ZONE-1")
      POD      = os.environ["POD_NAME"]
      NS       = os.environ["POD_NAMESPACE"]
      POD_IP   = os.environ.get("POD_IP", "")   # observability only — never written to Consul

      log("pod=" + POD + " ns=" + NS + " role=" + POD_ROLE)
      log("POD_IP=" + POD_IP + " — NOT written to Consul (pod IP never exposed)")

      # ── Detect MacVLAN IP (retry 30x — net1 may not be up immediately) ───
      MULTUS_IP = None
      for attempt in range(1, 31):
          for iface in ["net1", "eth1", "net0"]:
              ip = iface_ip(iface)
              if ip:
                  log("MULTUS_IP=" + ip + " on " + iface + " (attempt " + str(attempt) + ")")
                  MULTUS_IP = ip
                  break
          if MULTUS_IP:
              break
          log("Attempt " + str(attempt) + "/30: Multus NIC not ready, retrying...")
          time.sleep(2)

      if not MULTUS_IP:
          log("ERROR: no Multus IP after 30 attempts — exiting 0 (Consul Connect fallback)")
          sys.exit(0)

      # ── Safety guard — refuse to write pod/cluster IP to Consul ──────────
      # MacVLAN IPs are 192.168.x.x. Pod IPs are 10.244.x.x.
      # If the wrong interface is detected, abort — don't poison Consul.
      if MULTUS_IP.startswith("10.") or MULTUS_IP.startswith("172.1"):
          log("SAFETY ABORT: " + MULTUS_IP + " looks like a pod/cluster IP — "
              "refusing to write to Consul. Check macvlan interface config.")
          sys.exit(1)

      # ── K8s API via cluster IP (no DNS required) ─────────────────────────
      # KUBERNETES_SERVICE_HOST is injected by K8s — always the cluster IP.
      # Using it directly bypasses CoreDNS — works before DNS is reachable.
      K8S_HOST = os.environ.get("KUBERNETES_SERVICE_HOST", "")
      K8S_PORT = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
      K8S_URL  = "https://" + K8S_HOST + ":" + K8S_PORT
      TOKEN    = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
      CTX      = ssl.create_default_context(
                     cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")

      def k8s_patch(path, body):
          req = urllib.request.Request(K8S_URL + path, data=body, method="PATCH",
              headers={"Authorization": "Bearer " + TOKEN,
                       "Content-Type":  "application/strategic-merge-patch+json"})
          try:
              with urllib.request.urlopen(req, context=CTX, timeout=10) as r:
                  r.read(); return True
          except urllib.error.HTTPError as e:
              log("PATCH HTTP " + str(e.code) + ": " + e.read().decode()[:400])
          except Exception as e:
              log("PATCH error: " + str(e))
          return False

      # ── Build tag string (POD_IP deliberately excluded) ───────────────────
      # Consul Connect reads service-meta-* annotations — these always work.
      # service-tags annotation may be blocked by the connect-inject webhook
      # on some Consul versions — service-meta-* is the reliable path.
      tag = json.dumps({
          "service":     SVC_NAME,
          "MULTUS_IP":   MULTUS_IP,
          "MULTUS_NAME": NETNAME,
          "ZONE":        ZONE,
          "role":        POD_ROLE,
          "port":        POD_PORT,
      }, separators=(",", ":")).replace(",", "\\,")

      # ── Patch pod annotations ─────────────────────────────────────────────
      # consul.hashicorp.com/service-meta-* → Consul ServiceMeta (always lands)
      # consul.hashicorp.com/service-tags   → Consul Tags (best-effort)
      # mysql.agnoshin.io/*                 → internal observability only
      patch = json.dumps({"metadata": {"annotations": {
          # Consul metadata — MULTUS_IP and role only, NO pod IP
          "consul.hashicorp.com/service-tags":              tag,
          "consul.hashicorp.com/service-meta-multus_ip":    MULTUS_IP,
          "consul.hashicorp.com/service-meta-multus_name":  NETNAME,
          "consul.hashicorp.com/service-meta-zone":         ZONE,
          "consul.hashicorp.com/service-meta-role":         POD_ROLE,
          "consul.hashicorp.com/service-meta-port":         POD_PORT,
          # Observability — not used by any routing logic
          "mysql.agnoshin.io/multus-ip":   MULTUS_IP,
          "mysql.agnoshin.io/role":        POD_ROLE,
          "mysql.agnoshin.io/registered":  "true",
      }}}).encode()

      pod_path = "/api/v1/namespaces/" + NS + "/pods/" + POD
      if k8s_patch(pod_path, patch):
          log("PATCH OK — multus_ip=" + MULTUS_IP + " in Consul ServiceMeta/Tags")
          log("Pod IP (" + POD_IP + ") NOT written to Consul — correct.")
      else:
          log("PATCH failed — static placeholder annotations used as fallback")

      log("Done")
      sys.exit(0)
{{- end }}
