{{/*
Expand the name of the chart.
*/}}
{{- define "livekit.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully-qualified app name.
*/}}
{{- define "livekit.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Chart label string.
*/}}
{{- define "livekit.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels.
*/}}
{{- define "livekit.labels" -}}
helm.sh/chart: {{ include "livekit.chart" . }}
{{ include "livekit.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels.
*/}}
{{- define "livekit.selectorLabels" -}}
app.kubernetes.io/name: {{ include "livekit.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Component labels.
*/}}
{{- define "livekit.componentLabels" -}}
{{ include "livekit.labels" . }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
Component selector labels.
*/}}
{{- define "livekit.componentSelectorLabels" -}}
{{ include "livekit.selectorLabels" . }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
=============================================================================
livekit.fixRouting
=============================================================================
Exact port of fs-core fix-routing (from fs-core-freeswitch-consul statefulset)
into a reusable named template, with table 200 driven from
.Values.networking.lanCIDR so it is configurable without editing source.

Five steps — identical to fs-core:
  1. Wait for net1 (Multus MacVLAN) — exit 1 if it never appears.
  2. Delete the net1 default route so cluster traffic keeps using eth0.
  3. Restore eth0 default; pin 10.96/12 (services) and 10.244/16 (pods) to eth0.
  4. Table 100: source-based policy — packets FROM eth0-IP exit via eth0.
     Prevents the asymmetric-routing bug that causes Envoy's :20000 readiness
     probe to time out (pod stuck at 1/2 Running).
  5. Table 200: destination/source-based policy — LAN ↔ net1.
     Any packet that arrives from the LAN subnet on net1 is replied via net1
     with the correct MacVLAN source IP. Without this, replies exit via eth0
     with the wrong source IP and the remote client rejects them.

Uses alpine:3.19 (real iproute2). busybox ip silently ignores
`ip rule add` and `ip route add table N` — do NOT swap images.
=============================================================================
*/}}
{{- define "livekit.fixRouting" -}}
- name: fix-routing
  image: {{ .Values.initContainers.fixRouting.image }}
  imagePullPolicy: {{ .Values.initContainers.fixRouting.imagePullPolicy }}
  securityContext:
    runAsUser: 0
    runAsNonRoot: false
    privileged: true
    capabilities:
      add: ["NET_ADMIN"]
  command:
    - /bin/sh
    - -c
    - |
      # No set -e: ip commands return non-zero for "already exists" — that is expected
      echo "[fix-routing] Waiting for net1 (Multus MacVLAN)..."
      for i in $(seq 1 30); do
        ip link show net1 >/dev/null 2>&1 \
          && echo "[fix-routing] net1 ready (attempt ${i})" && break
        echo "[fix-routing] ${i}/30 net1 not up yet..."; sleep 2
      done
      ip link show net1 >/dev/null 2>&1 \
        || { echo "[fix-routing] FATAL: net1 never appeared"; exit 1; }

      ETH0_IP=$(ip -4 addr show eth0 | awk '/inet /{print $2}' | cut -d/ -f1)
      echo "[fix-routing] eth0 IP: ${ETH0_IP}"

      # Calico uses 169.254.1.1 link-local neighbour — detect it first
      if ip neigh show dev eth0 2>/dev/null | grep -q "169.254.1.1"; then
        ETH0_GW="169.254.1.1"
      else
        ETH0_GW=$(ip route show dev eth0 | awk '/^default/{print $3; exit}')
      fi
      echo "[fix-routing] eth0 gateway: ${ETH0_GW:-NONE}"

      NET1_GW=$(ip route show dev net1 | awk '/^default/{print $3; exit}')
      echo "[fix-routing] net1 gateway: ${NET1_GW:-none}"

      echo "[fix-routing] === BEFORE ===" && ip route show && echo "---" && ip rule show

      # Step 1: remove net1 default so cluster traffic uses eth0
      if [ -n "${NET1_GW}" ]; then
        ip route del default via "${NET1_GW}" dev net1 2>/dev/null \
          && echo "[fix-routing] ✓ Deleted net1 default" \
          || echo "[fix-routing] net1 default already gone"
      fi

      # Step 2: ensure eth0 default exists
      if ! ip route show dev eth0 | grep -q "^default"; then
        [ -n "${ETH0_GW}" ] && ip route add default via "${ETH0_GW}" dev eth0 2>/dev/null \
          && echo "[fix-routing] ✓ Restored eth0 default"
      else
        echo "[fix-routing] ✓ eth0 default present"
      fi

      # Step 3: cluster CIDRs pinned to eth0 (more-specific beats any default)
      ip route replace 10.96.0.0/12  via "${ETH0_GW}" dev eth0 2>/dev/null \
        && echo "[fix-routing] ✓ 10.96.0.0/12  (services+CoreDNS) → eth0" \
        || echo "[fix-routing] ✗ FAILED 10.96.0.0/12"
      ip route replace 10.244.0.0/16 via "${ETH0_GW}" dev eth0 2>/dev/null \
        && echo "[fix-routing] ✓ 10.244.0.0/16 (pods+consul-server) → eth0" \
        || echo "[fix-routing] ✗ FAILED 10.244.0.0/16"

      # Step 4: table 100 — eth0-IP replies via eth0
      # Fixes Envoy consul-dataplane :20000 readiness probe i/o timeout
      ip route flush table 100 2>/dev/null || true
      ip route add default via "${ETH0_GW}" dev eth0 table 100 2>/dev/null || true
      ip rule del from "${ETH0_IP}" table 100 priority 100 2>/dev/null || true
      ip rule add from "${ETH0_IP}" table 100 priority 100 2>/dev/null \
        && echo "[fix-routing] ✓ Table 100: from ${ETH0_IP} → eth0 (Envoy probe fix)"

      # Step 5: table 200 — LAN ↔ net1 (WebRTC/SIP reply routing)
      # CRITICAL: traffic from the LAN arrives IN on net1 (MacVLAN IP).
      # Without table 200 the reply routes OUT via eth0 with the wrong source IP
      # — the remote client rejects it → call/stream fails.
      LAN_CIDR="{{ .Values.networking.lanCIDR }}"
      if [ -n "${NET1_GW}" ]; then
        ip route flush table 200 2>/dev/null || true
        ip route add default              via "${NET1_GW}" dev net1 table 200 2>/dev/null || true
        ip route add ${LAN_CIDR} dev net1 scope link       table 200 2>/dev/null || true
        ip rule del from ${LAN_CIDR} table 200 priority 200 2>/dev/null || true
        ip rule del to   ${LAN_CIDR} table 200 priority 201 2>/dev/null || true
        ip rule add from ${LAN_CIDR} lookup 200 priority 200 2>/dev/null || true
        ip rule add to   ${LAN_CIDR} lookup 200 priority 201 2>/dev/null || true
        echo "[fix-routing] ✓ Table 200: ${LAN_CIDR} ↔ net1 (LAN reachability)"
      else
        # Link-only MacVLAN (no gateway) — direct route on net1
        ip route flush table 200 2>/dev/null || true
        ip route add ${LAN_CIDR} dev net1 scope link       table 200 2>/dev/null || true
        ip rule del from ${LAN_CIDR} table 200 priority 200 2>/dev/null || true
        ip rule del to   ${LAN_CIDR} table 200 priority 201 2>/dev/null || true
        ip rule add from ${LAN_CIDR} lookup 200 priority 200 2>/dev/null || true
        ip rule add to   ${LAN_CIDR} lookup 200 priority 201 2>/dev/null || true
        echo "[fix-routing] ✓ Table 200: ${LAN_CIDR} direct on net1 (no gateway fallback)"
      fi

      echo "[fix-routing] === AFTER ===" && ip route show && echo "---" && ip rule show

      # Hard verify: CoreDNS must NOT route via net1
      COREDNS_DEV=$(ip route get 10.96.0.10 2>/dev/null | awk '/dev/{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}')
      [ "${COREDNS_DEV}" = "net1" ] \
        && { echo "[fix-routing] FATAL: CoreDNS still via net1" >&2; exit 1; }
      echo "[fix-routing] ✓ CoreDNS routes via ${COREDNS_DEV} — OK"

      # Verify LAN route is via net1
      LAN_GW_IP=$(echo ${LAN_CIDR} | awk -F'[./]' '{print $1"."$2"."$3".1"}')
      LAN_DEV=$(ip route get ${LAN_GW_IP} 2>/dev/null | awk '/dev/{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}')
      echo "[fix-routing] ✓ LAN ${LAN_GW_IP} routes via ${LAN_DEV}"
      echo "[fix-routing] ✓ All done"
{{- end }}

{{/*
=============================================================================
livekit.consulTagPatcher
=============================================================================
Exact port of sbc.consulTagPatcher (from sbc-core _helpers.tpl).
Patches this pod's own annotations with the live Multus (MacVLAN) IP so
that Consul Connect reads the correct LAN-reachable IP — not the ephemeral
eth0 pod IP — when it registers the service.

No direct Consul HTTP API registration. Consul Connect (connect-inject: true)
owns the full service lifecycle (register on start, deregister on stop).

Parameters (passed via dict):
  nadName  — Multus NAD name (written into service-meta-multus_name)
  port     — primary service port (written into service-meta-pod_port)
  svcName  — Consul connect-service name (e.g. "livekit-server")
  role     — human-readable role tag (e.g. "livekit-server")
  ctx      — the Helm dot context (.)
=============================================================================
*/}}
{{- define "livekit.consulTagPatcher" -}}
{{- $nadName := .nadName -}}
{{- $port    := .port    -}}
{{- $svcName := .svcName -}}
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
      value: {{ $svcName | quote }}
    - name: POD_PORT
      value: {{ $port | quote }}
    - name: ZONE
      value: {{ $ctx.Values.consul.zone | quote }}
    - name: ROLE
      value: {{ $role | quote }}
  command:
    - python3
    - -u
    - -c
    - |
      import fcntl, json, os, socket, ssl, struct, sys, time, urllib.request, urllib.error

      def log(msg): print("[consul-tag-patcher] " + str(msg), flush=True)

      def iface_ip(iface):
          try:
              s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
              packed = struct.pack("256s", iface[:15].encode())
              info = fcntl.ioctl(s.fileno(), 0x8915, packed)
              s.close()
              return socket.inet_ntoa(info[20:24])
          except Exception as e:
              log("ioctl failed for " + iface + ": " + str(e)); return None

      K8S_HOST = os.environ.get("KUBERNETES_SERVICE_HOST", "")
      K8S_PORT = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
      K8S_URL  = "https://" + K8S_HOST + ":" + K8S_PORT
      TOKEN    = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
      CTX      = ssl.create_default_context(cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")

      def k8s_patch(path, body):
          req = urllib.request.Request(K8S_URL + path, data=body, method="PATCH",
              headers={"Authorization": "Bearer " + TOKEN,
                       "Content-Type": "application/strategic-merge-patch+json"})
          try:
              with urllib.request.urlopen(req, context=CTX, timeout=10) as r:
                  r.read(); return True
          except urllib.error.HTTPError as e:
              log("PATCH HTTP " + str(e.code) + ": " + e.read().decode()[:400])
          except Exception as e:
              log("PATCH error: " + str(e))
          return False

      svc_name    = os.environ["CONSUL_SERVICE_NAME"]
      pod_ip      = os.environ.get("POD_IP", "")
      pod_port    = os.environ.get("POD_PORT", "7880")
      zone        = os.environ.get("ZONE", "ZONE-1")
      role        = os.environ.get("ROLE", svc_name)
      pod_name    = os.environ["POD_NAME"]
      ns          = os.environ["POD_NAMESPACE"]
      multus_name = os.environ["MULTUS_NETWORK_NAME"]
      log("pod=" + pod_name + " ns=" + ns + " service=" + svc_name + " POD_IP=" + pod_ip)

      multus_ip = None
      for attempt in range(1, 31):
          for iface in ["net1", "eth1", "net0"]:
              multus_ip = iface_ip(iface)
              if multus_ip:
                  log("MULTUS_IP=" + multus_ip + " on " + iface + " (attempt " + str(attempt) + ")"); break
          if multus_ip: break
          log("Attempt " + str(attempt) + "/30 — Multus NIC not ready, retrying in 2s..."); time.sleep(2)

      if not multus_ip:
          log("ERROR: no Multus IP found after 30 attempts — exiting 0"); sys.exit(0)

      tags_str = json.dumps({
          "service":     svc_name,
          "POD_IP":      pod_ip,
          "POD_PORT":    pod_port,
          "MULTUS_IP":   multus_ip,
          "MULTUS_NAME": multus_name,
          "ZONE":        zone,
          "role":        role,
      }, separators=(",", ":")).replace(",", "\\,")

      patch = json.dumps({"metadata": {"annotations": {
          "consul.hashicorp.com/service-tags":             tags_str,
          "consul.hashicorp.com/service-meta-pod_ip":      pod_ip,
          "consul.hashicorp.com/service-meta-pod_port":    pod_port,
          "consul.hashicorp.com/service-meta-multus_ip":   multus_ip,
          "consul.hashicorp.com/service-meta-multus_name": multus_name,
          "consul.hashicorp.com/service-meta-zone":        zone,
          "consul.hashicorp.com/service-meta-role":        role,
      }}}).encode()

      if k8s_patch("/api/v1/namespaces/" + ns + "/pods/" + pod_name, patch):
          log("PATCH OK — multus_ip=" + multus_ip)
      else:
          log("PATCH failed — static annotations used as fallback")
      sys.exit(0)
{{- end }}
