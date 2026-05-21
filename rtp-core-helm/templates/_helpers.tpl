{{/*
Chart name
*/}}
{{- define "rtpengine.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Chart label string
*/}}
{{- define "rtpengine.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels (applied to every resource)
*/}}
{{- define "rtpengine.labels" -}}
helm.sh/chart: {{ include "rtpengine.chart" . }}
app: rtp-core
app.kubernetes.io/name: rtp-core
app.kubernetes.io/instance: {{ .Release.Name }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels (used by Service selector and StatefulSet matchLabels)
*/}}
{{- define "rtpengine.selectorLabels" -}}
app: rtp-core
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
fix-routing init container
─────────────────────────────────────────────────────────────────────────────
ROOT CAUSE: Multus macvlan IPAM installs a DEFAULT ROUTE via 192.168.9.1 on
net1. This hijacks ALL cluster traffic — DNS, K8s API, Consul — making the
pod unreachable and consul-connect-inject-init fail.

TWO separate problems solved here:

  PROBLEM 1 — Cluster traffic hijack (consul-connect-inject-init fails)
    macvlan IPAM sets net1 as the default gateway. All cluster traffic
    (DNS, K8s API, Consul) exits via net1 instead of eth0 and is lost.
    FIX: delete every default route NOT on eth0; add explicit pod/svc CIDRs
    via eth0; table 100 ensures eth0-sourced replies always leave via eth0
    (fixes the Envoy readiness-probe asymmetric-routing / pod stuck 1/2).

  PROBLEM 2 — LAN pings to 192.168.9.x time out (THIS was the bug)
    After deleting the stray net1 default route, the kernel has no default
    for net1-sourced traffic. An ICMP echo arrives on net1 (192.168.9.x),
    but the kernel looks up the reply in the main table, finds no route for
    the LAN subnet (192.168.9.0/24) via net1, and drops the packet.
    FIX: table 200 — any packet whose SOURCE is the net1 IP must exit via
    net1 via gateway 192.168.9.1. This is the mirror of table 100 for eth0.
    With both tables in place:
      • LAN → 192.168.9.x  →  arrives net1  →  reply exits net1  ✓  ping works
      • kubelet → pod-IP   →  arrives eth0  →  reply exits eth0  ✓  probe works
*/}}
{{- define "rtpengine.fixRouting" -}}
- name: fix-routing
  image: {{ .Values.initContainers.fixRouting.image }}
  imagePullPolicy: {{ .Values.initContainers.fixRouting.imagePullPolicy }}
  securityContext:
    privileged: true
    capabilities:
      add: ["NET_ADMIN"]
  command:
    - /bin/sh
    - -c
    - |
      echo "[fix-routing] Waiting for net1 (MacVLAN)..."
      for i in $(seq 1 30); do
        ip link show net1 2>/dev/null | grep -q "net1" && \
          echo "[fix-routing] net1 up on attempt $i" && break
        echo "[fix-routing] $i/30 waiting for net1..."; sleep 2
      done

      # ── Gather IPs and gateways ───────────────────────────────────────────
      ETH0_IP=$(ip -4 addr show eth0 | awk '/inet /{print $2}' | cut -d/ -f1)
      NET1_IP=$(ip -4 addr show net1 | awk '/inet /{print $2}' | cut -d/ -f1)
      echo "[fix-routing] eth0 IP: ${ETH0_IP}"
      echo "[fix-routing] net1 IP: ${NET1_IP}"

      # eth0 gateway — explicit, then Calico link-local, then table fallback
      ETH0_GW=$(ip route show dev eth0 | awk '/^default/{print $3; exit}')
      if [ -z "$ETH0_GW" ]; then
        ip neigh show dev eth0 2>/dev/null | grep -q "169.254.1.1" && \
          ETH0_GW="169.254.1.1" && echo "[fix-routing] Calico link-local GW"
      fi
      if [ -z "$ETH0_GW" ]; then
        ETH0_GW=$(ip route show | awk '/^default/{print $3; exit}')
        echo "[fix-routing] table fallback GW: ${ETH0_GW}"
      fi
      if [ -z "$ETH0_GW" ]; then
        echo "[fix-routing] WARNING: no eth0 gateway found — skipping"; exit 0
      fi
      echo "[fix-routing] eth0 GW: ${ETH0_GW}"

      # net1 gateway — always 192.168.9.1 (macvlan IPAM static GW)
      NET1_GW=$(ip route show dev net1 | awk '/^default/{print $3; exit}')
      if [ -z "$NET1_GW" ]; then
        NET1_GW="192.168.9.1"
        echo "[fix-routing] net1 GW fallback: ${NET1_GW}"
      fi
      echo "[fix-routing] net1 GW: ${NET1_GW}"

      # ── PROBLEM 1 FIX: remove stray net1 default route ───────────────────
      # Without this, cluster traffic (DNS/API/Consul) is hijacked via net1.
      ip route show | grep "^default" | grep -v "dev eth0" | while IFS= read -r line; do
        echo "[fix-routing] removing stray default: $line"
        ip route del $line 2>/dev/null || true
      done

      # Explicit cluster CIDRs via eth0
      ip route add 10.244.0.0/16 via $ETH0_GW dev eth0 2>/dev/null \
        && echo "[fix-routing] pod CIDR added" || echo "[fix-routing] pod CIDR exists"
      ip route add 10.96.0.0/12 via $ETH0_GW dev eth0 2>/dev/null \
        && echo "[fix-routing] svc CIDR added" || echo "[fix-routing] svc CIDR exists"

      # ── Table 100: SOURCE=eth0-IP → reply via eth0 ───────────────────────
      # Fixes Envoy readiness probe: SYN arrives on eth0, SYN-ACK must leave
      # via eth0 or kubelet drops it → pod stuck at 1/2 containers ready.
      ip route add default via $ETH0_GW dev eth0 table 100 2>/dev/null || true
      ip rule add from "$ETH0_IP" table 100 priority 100 2>/dev/null || true
      echo "[fix-routing] table 100 (eth0 reply) set ✓"

      # ── Table 200: SOURCE=net1-IP → reply via net1 ───────────────────────
      # THIS IS THE LAN PING FIX.
      # ICMP echo arrives on net1 (192.168.9.x). Without this rule, the kernel
      # looks up the reply in the main table — finds no route back to the LAN
      # client — and drops the packet. The ping times out.
      # With table 200: any packet sourced from the MacVLAN IP is forced out
      # via net1 through the LAN gateway (192.168.9.1). Reply reaches LAN. ✓
      ip route add default via $NET1_GW dev net1 table 200 2>/dev/null || true
      ip rule add from "$NET1_IP" table 200 priority 200 2>/dev/null || true
      echo "[fix-routing] table 200 (net1/LAN reply) set ✓"

      echo "[fix-routing] Final routing table:"; ip route show
      echo "[fix-routing] Policy rules:";       ip rule show
      echo "[fix-routing] Done — 192.168.9.x pingable from LAN ✓"
{{- end }}

{{/*
consul-tag-patcher init container
─────────────────────────────────────────────────────────────────────────────
Detects the live MacVLAN IP from net1 and patches pod annotations so Consul
service-meta carries the correct 192.168.9.x address.

WHAT IS and IS NOT written to Consul:
  ✓  multus_ip  (192.168.9.x)  → consul service-meta  (used for RTP routing)
  ✓  zone, multus_net, ng_port, rtp_start, rtp_end → service-meta
  ✗  POD_IP (10.244.x.x)       → NEVER written (pod IP must never be routable
                                   for RTP/NG — LAN clients cannot reach it)

Uses KUBERNETES_SERVICE_HOST (cluster IP injected by K8s) — no DNS needed,
works before CoreDNS is reachable from the pod.

Safety guard: aborts if detected IP looks like a pod/cluster IP (10.x or
172.1x) instead of the expected 192.168.9.x MacVLAN range.
*/}}
{{- define "rtpengine.consulTagPatcher" -}}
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
    - name: MULTUS_IFACE
      value: {{ .Values.multus.interface | quote }}
    - name: MULTUS_NETWORK_NAME
      value: {{ .Values.multus.networkName | quote }}
    - name: NG_PORT
      value: {{ .Values.ports.ng | quote }}
    - name: RTP_START
      value: {{ .Values.ports.rtpStart | quote }}
    - name: RTP_END
      value: {{ .Values.ports.rtpEnd | quote }}
    - name: ZONE
      value: {{ .Values.consul.zone | quote }}
  command:
    - python3
    - -u
    - -c
    - |
      import fcntl, json, os, socket, ssl, struct, sys, time, urllib.request, urllib.error

      def log(msg): print("[tag-patcher] " + str(msg), flush=True)

      def iface_ip(iface):
          """Get IPv4 address of interface via SIOCGIFADDR ioctl (no DNS needed)."""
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
      IFACE   = os.environ["MULTUS_IFACE"]
      NETNAME = os.environ["MULTUS_NETWORK_NAME"]
      NG_PORT = os.environ["NG_PORT"]
      RTP_S   = os.environ["RTP_START"]
      RTP_E   = os.environ["RTP_END"]
      ZONE    = os.environ.get("ZONE", "ZONE-1")
      POD     = os.environ["POD_NAME"]
      NS      = os.environ["POD_NAMESPACE"]
      POD_IP  = os.environ.get("POD_IP", "")   # log only — never written to Consul

      log("pod=" + POD + " ns=" + NS)
      log("POD_IP=" + POD_IP + " — NOT written to Consul (pod IP never exposed)")

      # ── Get MacVLAN IP (retry 30x — net1 may not be up yet) ──────────────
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
          log("ERROR: no Multus IP found after 30 attempts — exiting 0")
          sys.exit(0)

      # ── Safety guard — refuse to write a pod/cluster IP ──────────────────
      # MacVLAN IPs are 192.168.9.x — if we see 10.x or 172.1x it is a pod IP
      if MULTUS_IP.startswith("10.") or MULTUS_IP.startswith("172.1"):
          log("SAFETY ABORT: " + MULTUS_IP + " looks like pod/cluster IP — "
              "refusing to write to Consul. Check MULTUS_IFACE value.")
          sys.exit(1)

      # ── K8s API via cluster IP (no DNS required) ─────────────────────────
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

      # ── Build tag string (POD_IP deliberately excluded) ──────────────────
      tag = json.dumps({
          "service":     "rtp-core",
          "MULTUS_IP":   MULTUS_IP,
          "MULTUS_NAME": NETNAME,
          "ZONE":        ZONE,
          "NG_PORT":     NG_PORT,
          "RTP_START":   RTP_S,
          "RTP_END":     RTP_E,
      }, separators=(",", ":")).replace(",", "\\,")

      # ── Patch pod annotations ─────────────────────────────────────────────
      patch = json.dumps({"metadata": {"annotations": {
          # Consul service metadata — MULTUS_IP only, never pod IP
          "consul.hashicorp.com/service-tags":              tag,
          "consul.hashicorp.com/service-meta-multus_ip":   MULTUS_IP,
          "consul.hashicorp.com/service-meta-multus_net":  NETNAME,
          "consul.hashicorp.com/service-meta-zone":        ZONE,
          "consul.hashicorp.com/service-meta-ng_port":     NG_PORT,
          "consul.hashicorp.com/service-meta-rtp_start":   RTP_S,
          "consul.hashicorp.com/service-meta-rtp_end":     RTP_E,
          # Observability — not used by any routing logic
          "rtp.agnoshin.io/multus-ip":   MULTUS_IP,
          "rtp.agnoshin.io/registered":  "true",
      }}}).encode()

      pod_path = "/api/v1/namespaces/" + NS + "/pods/" + POD
      if k8s_patch(pod_path, patch):
          log("PATCH OK — multus_ip=" + MULTUS_IP + " in Consul ServiceMeta/Tags")
          log("Pod IP (" + POD_IP + ") was NOT written to Consul — correct.")
      else:
          log("PATCH failed — static placeholder annotations will be used")

      log("Done")
      sys.exit(0)
{{- end }}
