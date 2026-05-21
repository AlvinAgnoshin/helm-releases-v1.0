{{/*
Chart name
*/}}
{{- define "kamailio-dmq.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Chart label string
*/}}
{{- define "kamailio-dmq.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels (applied to every resource)
*/}}
{{- define "kamailio-dmq.labels" -}}
helm.sh/chart: {{ include "kamailio-dmq.chart" . }}
app: {{ .Values.name }}
app.kubernetes.io/name: {{ .Values.name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels (used by Service selector and StatefulSet matchLabels)
*/}}
{{- define "kamailio-dmq.selectorLabels" -}}
app: {{ .Values.name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
multus.nadNetworkAnnotation  (v1.2 — shared-pool, no per-pod suffix)
─────────────────────────────────────────────────────────────────────
v1.1 built a per-pod annotation (macvlan-…-pod0, macvlan-…-pod1) and
tried to patch it from an init container. That is fundamentally broken:
Multus reads the annotation at pod-sandbox creation, before any init
container runs — so every pod got pod-0's NAD and pod-1 died with
"Could not allocate IP in range: 192.168.9.60".

v1.2 fix: one shared NAD per role. The annotation is identical for all
pods. Whereabouts IPAM allocates a unique IP per pod from the shared pool.
No patching needed, no network-selector init container.

Returns the comma-separated list of shared NAD names to attach.
Called with the root context (.).
Interface order: private first (net1), then public slots (net2, net3, …).
*/}}
{{- define "multus.nadNetworkAnnotation" -}}
{{- $names := list -}}

{{/* Private: one shared NAD if any pod has privateInterface.enabled */}}
{{- $anyPrivate := false -}}
{{- range .Values.multus.pods -}}
  {{- if .privateInterface.enabled -}}{{- $anyPrivate = true -}}{{- end -}}
{{- end -}}
{{- if $anyPrivate -}}
  {{- $names = append $names .Values.multus.privateInterfaceNamePrefix -}}
{{- end -}}

{{/* Public: one shared NAD per slot if any pod has publicInterface.enabled */}}
{{- $maxPubCount := 0 -}}
{{- range .Values.multus.pods -}}
  {{- if .publicInterface.enabled -}}
    {{- $cnt := len .publicInterface.ipam -}}
    {{- if gt $cnt $maxPubCount -}}{{- $maxPubCount = $cnt -}}{{- end -}}
  {{- end -}}
{{- end -}}
{{- range $slot := until $maxPubCount -}}
  {{- $pubNum := add $slot 1 -}}
  {{- if eq $pubNum 1 -}}
    {{- $names = append $names $.Values.multus.publicInterfaceNamePrefix -}}
  {{- else -}}
    {{- $names = append $names (printf "%s-pub%d" $.Values.multus.publicInterfaceNamePrefix $pubNum) -}}
  {{- end -}}
{{- end -}}

{{- join "," $names -}}
{{- end }}

{{/*
multus.totalInterfaceCount  (v1.2 — same count for every pod, derived from shared NAD list)
────────────────────────────────────────────────────────────────────────────────────────────
Returns the total number of Multus interfaces that will be attached to every pod.
(Private count + max public count across all pods.)
*/}}
{{- define "multus.totalInterfaceCount" -}}
{{- $count := 0 -}}
{{- $anyPrivate := false -}}
{{- range .Values.multus.pods -}}
  {{- if .privateInterface.enabled -}}{{- $anyPrivate = true -}}{{- end -}}
{{- end -}}
{{- if $anyPrivate -}}{{- $count = add $count 1 -}}{{- end -}}
{{- $maxPub := 0 -}}
{{- range .Values.multus.pods -}}
  {{- if .publicInterface.enabled -}}
    {{- $cnt := len .publicInterface.ipam -}}
    {{- if gt $cnt $maxPub -}}{{- $maxPub = $cnt -}}{{- end -}}
  {{- end -}}
{{- end -}}
{{- $count = add $count $maxPub -}}
{{- $count -}}
{{- end }}

{{/*
multus.ordinalPrivPubMap  (v1.2)
────────────────────────────────
Builds "priv,pub|priv,pub|…" map used by fix-routing and consul-tag-patcher
to know how many interfaces of each type their pod has.

In v1.2 every pod gets the same shared NADs, so every pod has the same
private count (0 or 1) and the same public count. The map is still emitted
for compatibility with the init-container scripts.
*/}}
{{- define "multus.ordinalPrivPubMap" -}}
{{- $parts := list -}}
{{- $anyPrivate := false -}}
{{- range .Values.multus.pods -}}
  {{- if .privateInterface.enabled -}}{{- $anyPrivate = true -}}{{- end -}}
{{- end -}}
{{- $maxPub := 0 -}}
{{- range .Values.multus.pods -}}
  {{- if .publicInterface.enabled -}}
    {{- $cnt := len .publicInterface.ipam -}}
    {{- if gt $cnt $maxPub -}}{{- $maxPub = $cnt -}}{{- end -}}
  {{- end -}}
{{- end -}}
{{- $priv := 0 -}}
{{- if $anyPrivate -}}{{- $priv = 1 -}}{{- end -}}
{{- range .Values.multus.pods -}}
  {{- $parts = append $parts (printf "%d,%d" $priv $maxPub) -}}
{{- end -}}
{{- join "|" $parts -}}
{{- end }}

{{/*
sbc.fixRouting  (v1.2)
───────────────────────
Ordinal-aware routing init container. Unchanged from v1.1 except it uses
multus.ordinalPrivPubMap (which is now uniform across pods).
*/}}
{{- define "sbc.fixRouting" -}}
{{- $ordinalMap := include "multus.ordinalPrivPubMap" . -}}
- name: fix-routing
  image: {{ .Values.initContainers.fixRouting.image }}
  imagePullPolicy: {{ .Values.initContainers.fixRouting.imagePullPolicy }}
  securityContext:
    privileged: true
    capabilities:
      add: ["NET_ADMIN"]
  env:
    - name: POD_NAME
      valueFrom:
        fieldRef:
          fieldPath: metadata.name
    - name: ORDINAL_NAD_MAP
      value: {{ $ordinalMap | quote }}
  command:
    - /bin/sh
    - -c
    - |
      # Derive ordinal from pod name (e.g. sbc-core-1 → 1)
      ORDINAL=$(echo "${POD_NAME}" | awk -F'-' '{print $NF}')
      echo "[fix-routing] Pod ordinal: ${ORDINAL}"

      # Parse ORDINAL_NAD_MAP ("priv,pub|priv,pub|...")
      # Extract the Nth segment (0-based)
      SEGMENT=$(echo "${ORDINAL_NAD_MAP}" | tr '|' '\n' | sed -n "$((ORDINAL + 1))p")
      PRIV_COUNT=$(echo "${SEGMENT}" | cut -d',' -f1)
      PUB_COUNT=$(echo "${SEGMENT}" | cut -d',' -f2)
      TOTAL_IFACES=$((PRIV_COUNT + PUB_COUNT))
      echo "[fix-routing] Interfaces → private=${PRIV_COUNT} public=${PUB_COUNT} total=${TOTAL_IFACES}"

      for NET_N in $(seq 1 ${TOTAL_IFACES}); do
        IFACE="net${NET_N}"
        for i in $(seq 1 30); do
          ip link show "${IFACE}" 2>/dev/null | grep -q "${IFACE}" && \
            echo "[fix-routing] ${IFACE} up on attempt $i" && break
          echo "[fix-routing] $i/30 waiting for ${IFACE}..."; sleep 2
        done
      done

      ETH0_IP=$(ip -4 addr show eth0 | awk '/inet /{print $2}' | cut -d/ -f1)
      echo "[fix-routing] eth0 IP: ${ETH0_IP}"

      ETH0_GW=$(ip route show dev eth0 | grep default | head -1 | awk '{print $3}')
      echo "[fix-routing] eth0 gw: ${ETH0_GW:-not found}"
      if [ -z "$ETH0_GW" ]; then
        if ip neigh show dev eth0 2>/dev/null | grep -q "169.254.1.1"; then
          ETH0_GW="169.254.1.1"; echo "[fix-routing] Calico fallback: $ETH0_GW"
        else
          ETH0_GW=$(ip route show | grep "^default" | head -1 | awk '{print $3}')
          echo "[fix-routing] table fallback: ${ETH0_GW:-none}"
        fi
      fi
      if [ -z "$ETH0_GW" ]; then echo "[fix-routing] FATAL: no gateway found"; exit 0; fi

      ip route add 10.244.0.0/16 via $ETH0_GW dev eth0 2>/dev/null \
        && echo "[fix-routing] pod CIDR added" || echo "[fix-routing] pod CIDR exists"
      ip route add 10.96.0.0/12 via $ETH0_GW dev eth0 2>/dev/null \
        && echo "[fix-routing] svc CIDR added" || echo "[fix-routing] svc CIDR exists"

      ip route add default via $ETH0_GW dev eth0 table 100 2>/dev/null || true
      ip rule add from "$ETH0_IP" table 100 priority 100 2>/dev/null || true

      echo "[fix-routing] routing table:"; ip route show
      echo "[fix-routing] policy rules:"; ip rule show
      echo "[fix-routing] all interfaces:"; ip addr show
{{- end }}

{{/*
sbc.consulTagPatcher  (v1.2)
─────────────────────────────
Ordinal-aware consul-tag-patcher. Uses shared NAD names (no -podN suffix).
PRIVATE_NAD_MAP and PUBLIC_NAD_MAP now hold the same shared NAD name for
every pod ordinal so the patcher labels Consul correctly.
*/}}
{{- define "sbc.consulTagPatcher" -}}
{{- $ctx  := .ctx -}}
{{- $port := .port -}}

{{- $ordinalMap := include "multus.ordinalPrivPubMap" $ctx -}}

{{/* Shared private NAD name — same for every ordinal */}}
{{- $privNadName := "" -}}
{{- range $ctx.Values.multus.pods -}}
  {{- if .privateInterface.enabled -}}
    {{- $privNadName = $ctx.Values.multus.privateInterfaceNamePrefix -}}
  {{- end -}}
{{- end -}}

{{/* Build privNadMap: "sharedName|sharedName|…" (one entry per pod) */}}
{{- $privNadParts := list -}}
{{- range $ctx.Values.multus.pods -}}
  {{- $privNadParts = append $privNadParts $privNadName -}}
{{- end -}}

{{/* Build pubNadMap: shared pub NAD names, same for every ordinal */}}
{{- $maxPub := 0 -}}
{{- range $ctx.Values.multus.pods -}}
  {{- if .publicInterface.enabled -}}
    {{- $cnt := len .publicInterface.ipam -}}
    {{- if gt $cnt $maxPub -}}{{- $maxPub = $cnt -}}{{- end -}}
  {{- end -}}
{{- end -}}
{{- $pubNadSlotNames := list -}}
{{- range $slot := until $maxPub -}}
  {{- $pubNum := add $slot 1 -}}
  {{- if eq $pubNum 1 -}}
    {{- $pubNadSlotNames = append $pubNadSlotNames $ctx.Values.multus.publicInterfaceNamePrefix -}}
  {{- else -}}
    {{- $pubNadSlotNames = append $pubNadSlotNames (printf "%s-pub%d" $ctx.Values.multus.publicInterfaceNamePrefix $pubNum) -}}
  {{- end -}}
{{- end -}}
{{- $pubNadPerPod := join "," $pubNadSlotNames -}}
{{- $pubNadParts  := list -}}
{{- range $ctx.Values.multus.pods -}}
  {{- $pubNadParts = append $pubNadParts $pubNadPerPod -}}
{{- end -}}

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
    - name: CONSUL_SERVICE_NAME
      value: {{ $ctx.Values.consul.connectService | quote }}
    - name: POD_PORT
      value: {{ $port | quote }}
    - name: ZONE
      value: {{ $ctx.Values.consul.zone | quote }}
    - name: ORDINAL_NAD_MAP
      value: {{ $ordinalMap | quote }}
    - name: PRIVATE_NAD_MAP
      value: {{ join "|" $privNadParts | quote }}
    - name: PUBLIC_NAD_MAP
      value: {{ join "|" $pubNadParts | quote }}
  command:
    - python3
    - -u
    - -c
    - |
      import fcntl, json, os, socket, ssl, struct, sys, time, urllib.request, urllib.error

      def log(msg): print("[tag-patcher] " + str(msg), flush=True)

      def iface_ip(iface):
          try:
              s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
              packed = struct.pack("256s", iface[:15].encode())
              info = fcntl.ioctl(s.fileno(), 0x8915, packed)
              s.close()
              return socket.inet_ntoa(info[20:24])
          except Exception as e:
              log("ioctl failed for " + iface + ": " + str(e))
              return None

      def wait_for_iface(iface, retries=30, delay=2):
          for attempt in range(1, retries + 1):
              ip = iface_ip(iface)
              if ip:
                  log(iface + " IP=" + ip + " (attempt " + str(attempt) + ")")
                  return ip
              log("Attempt " + str(attempt) + "/" + str(retries) +
                  ": " + iface + " not ready, retrying in " + str(delay) + "s...")
              time.sleep(delay)
          return None

      def k8s_patch(url, token, ctx, path, body):
          req = urllib.request.Request(url + path, data=body, method="PATCH",
              headers={"Authorization": "Bearer " + token,
                       "Content-Type": "application/strategic-merge-patch+json"})
          try:
              with urllib.request.urlopen(req, context=ctx, timeout=10) as r:
                  r.read(); return True
          except urllib.error.HTTPError as e:
              log("PATCH HTTP " + str(e.code) + ": " + e.read().decode()[:400])
          except Exception as e:
              log("PATCH error: " + str(e))
          return False

      pod_name = os.environ["POD_NAME"]
      ordinal  = int(pod_name.rsplit("-", 1)[-1])
      log("pod=" + pod_name + " ordinal=" + str(ordinal))

      ordinal_map  = os.environ.get("ORDINAL_NAD_MAP", "")
      segments     = ordinal_map.split("|")
      segment      = segments[ordinal] if ordinal < len(segments) else "0,0"
      priv_count, pub_count = [int(x) for x in segment.split(",")]
      log("private_count=" + str(priv_count) + " public_count=" + str(pub_count))

      priv_nad_map = os.environ.get("PRIVATE_NAD_MAP", "").split("|")
      pub_nad_map  = os.environ.get("PUBLIC_NAD_MAP",  "").split("|")

      priv_names = ([n for n in priv_nad_map[ordinal].split(",") if n]
                    if ordinal < len(priv_nad_map) else [])
      pub_names  = ([n for n in pub_nad_map[ordinal].split(",") if n]
                    if ordinal < len(pub_nad_map) else [])

      pod_ip   = os.environ.get("POD_IP",   "")
      pod_port = os.environ.get("POD_PORT", "5060")
      zone     = os.environ.get("ZONE",     "ZONE-1")
      ns       = os.environ["POD_NAMESPACE"]
      svc_name = os.environ["CONSUL_SERVICE_NAME"]

      K8S_HOST = os.environ.get("KUBERNETES_SERVICE_HOST", "")
      K8S_PORT = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
      K8S_URL  = "https://" + K8S_HOST + ":" + K8S_PORT
      TOKEN    = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
      CTX      = ssl.create_default_context(
                     cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")

      priv_ips = []
      pub_ips  = []
      net_idx  = 1

      for n in range(priv_count):
          iface = "net" + str(net_idx)
          ip = wait_for_iface(iface)
          if not ip:
              log("ERROR: " + iface + " (private-" + str(n+1) + ") got no IP after 30 attempts")
              sys.exit(0)
          priv_ips.append(ip)
          net_idx += 1

      for n in range(pub_count):
          iface = "net" + str(net_idx)
          ip = wait_for_iface(iface)
          if not ip:
              log("ERROR: " + iface + " (public-" + str(n+1) + ") got no IP after 30 attempts")
              sys.exit(0)
          pub_ips.append(ip)
          net_idx += 1

      log("Private IPs : " + str(priv_ips))
      log("Public  IPs : " + str(pub_ips))

      annotations = {
          "consul.hashicorp.com/service-meta-pod_ip":   pod_ip,
          "consul.hashicorp.com/service-meta-pod_port": pod_port,
          "consul.hashicorp.com/service-meta-zone":     zone,
      }

      for i, ip in enumerate(priv_ips):
          suffix = "" if len(priv_ips) == 1 else "_" + str(i + 1)
          annotations["consul.hashicorp.com/service-meta-private_multus_ip" + suffix] = ip
          annotations["consul.hashicorp.com/service-meta-private_multus_name" + suffix] = (
              priv_names[i] if i < len(priv_names) else "")

      for i, ip in enumerate(pub_ips):
          suffix = "" if len(pub_ips) == 1 else "_" + str(i + 1)
          annotations["consul.hashicorp.com/service-meta-public_multus_ip" + suffix] = ip
          annotations["consul.hashicorp.com/service-meta-public_multus_name" + suffix] = (
              pub_names[i] if i < len(pub_names) else "")

      tags_dict = dict(service=svc_name, POD_IP=pod_ip, POD_PORT=pod_port, ZONE=zone)
      for i, ip in enumerate(priv_ips):
          tags_dict["PRIVATE_MULTUS_IP_" + str(i + 1)] = ip
      for i, ip in enumerate(pub_ips):
          tags_dict["PUBLIC_MULTUS_IP_" + str(i + 1)] = ip

      tags_str = json.dumps(tags_dict, separators=(",", ":")).replace(",", "\\,")
      annotations["consul.hashicorp.com/service-tags"] = tags_str

      patch = json.dumps({"metadata": {"annotations": annotations}}).encode()

      if k8s_patch(K8S_URL, TOKEN, CTX,
                   "/api/v1/namespaces/" + ns + "/pods/" + pod_name, patch):
          log("PATCH OK — " + str(len(priv_ips)) + " private + " +
              str(len(pub_ips)) + " public IPs registered for ordinal " + str(ordinal))
      else:
          log("PATCH failed — static annotations used as fallback")
      sys.exit(0)
{{- end }}
