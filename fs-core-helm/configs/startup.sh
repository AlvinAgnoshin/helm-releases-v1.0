#!/bin/bash
# =============================================================================
# startup.sh — FreeSWITCH (fs-core) Pod Entrypoint
# =============================================================================
# 1. Fetches runtime config blob from Consul KV at fs-core-v1/zone-1/config
# 2. Parses KEY=VALUE lines into shell variables
# 3. Detects Multus IP (net1) for Sofia SIP binding
# 4. Writes a fresh xml_curl.conf.xml with ROUTING_SERVICE_URL substituted
# 5. exec freeswitch
# =============================================================================

set -uo pipefail

CONSUL_URL="${CONSUL_HTTP_ADDR:-https://consul-server.consul.svc.cluster.local:8501}"
CONSUL_TOKEN="${CONSUL_HTTP_TOKEN:-693c91b6-88d9-87b2-3331-e6025c8f2cb8}"
KV_KEY="fs-core-v1/zone-1/config"

XML_CURL_TEMPLATE="/configs/templates/xml_curl.conf.xml.template"
XML_CURL_OUTPUT="/usr/local/freeswitch/conf/autoload_configs/xml_curl.conf.xml"

VARS_TEMPLATE="/configs/templates/vars.xml.template"
VARS_OUTPUT="/usr/local/freeswitch/conf/vars.xml"

# =============================================================================
# Logging helpers (same style as VESL service)
# =============================================================================
log_header()  { echo ""; echo "┌─────────────────────────────────────────────────────────────┐"; printf "│  %-61s│\n" "$1"; echo "└─────────────────────────────────────────────────────────────┘"; }
log_section() { echo ""; echo "  ── $1"; echo ""; }
log_ok()      { printf "  ✔  %-40s %s\n" "$1" "${2:-}"; }
log_warn()    { printf "  ⚠  %s\n" "$1"; }
log_err()     { printf "  ✘  %s\n" "$1" >&2; }
log_info()    { printf "  ℹ  %s\n" "$1"; }
log_kv()      { printf "     %-32s %s\n" "$1:" "$2"; }

log_header "fs-core — Pod Startup"

# =============================================================================
# STEP 1 — FETCH CONFIG BLOB FROM CONSUL KV
# =============================================================================
echo ""
echo "  [1/4] Fetching config blob from Consul KV"
log_kv "Consul URL" "${CONSUL_URL}"
log_kv "KV key"     "${KV_KEY}"

RAW_CONFIG=$(curl -sk --max-time 10 \
    -H "X-Consul-Token: ${CONSUL_TOKEN}" \
    "${CONSUL_URL}/v1/kv/${KV_KEY}?raw" 2>/dev/null || true)

if [[ -z "${RAW_CONFIG}" ]]; then
    log_err "Failed to fetch Consul KV key: ${KV_KEY}"
    log_err "Ensure the key exists and the token has read access."
    exit 1
fi

log_ok "Config blob fetched" "($(echo "${RAW_CONFIG}" | grep -c '=') keys)"

# =============================================================================
# STEP 2 — PARSE BLOB INTO SHELL VARIABLES
# =============================================================================
echo ""
echo "  [2/4] Parsing config keys"

while IFS='=' read -r key value; do
    [[ "${key}" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${key// }" ]]             && continue
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    [[ -z "${key}" ]] && continue
    export "${key}"="${value}"
    log_ok "${key}"
done <<< "${RAW_CONFIG}"

# Validate required variables
REQUIRED_VARS=(
    ROUTING_SERVICE_URL
    DIRECTORY_SERVICE_URL
)

MISSING=0
for var in "${REQUIRED_VARS[@]}"; do
    if [[ -z "${!var:-}" ]]; then
        log_err "Required variable not found in blob: ${var}"
        MISSING=$((MISSING + 1))
    fi
done
[[ "${MISSING}" -gt 0 ]] && { log_err "${MISSING} required variable(s) missing — aborting."; exit 1; }

log_ok "All required variables resolved"

# =============================================================================
# STEP 3 — DETECT MULTUS IP (net1 MacVLAN interface)
# =============================================================================
echo ""
echo "  [3/4] Detecting Multus IP for Sofia SIP binding"

log_section "Multus IP (net1)"
MACVLAN_IP=""
MACVLAN_IFACE=""

for iface in net1 eth1 net0; do
    for i in $(seq 1 30); do
        MACVLAN_IP=$(ip addr show "${iface}" 2>/dev/null \
            | awk '/inet /{print $2}' \
            | cut -d/ -f1)
        if [[ -n "${MACVLAN_IP}" ]]; then
            MACVLAN_IFACE="${iface}"
            log_ok "Multus IP" "${MACVLAN_IP} on ${MACVLAN_IFACE}"
            break 2
        fi
        log_warn "Attempt ${i}/30 — ${iface} not ready, waiting 2s..."
        sleep 2
    done
done

if [[ -z "${MACVLAN_IP}" ]]; then
    log_err "Cannot detect Multus IP after 60s — aborting."
    exit 1
fi

# Pod IP for reference only
POD_IP=$(ip -4 addr show eth0 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 || echo "unknown")
log_info "Pod IP (eth0): ${POD_IP} [for logging only — NOT used for Sofia]"

# =============================================================================
# STEP 4 — RENDER CONFIGS WITH SUBSTITUTED VALUES
# =============================================================================
echo ""
echo "  [4/4] Rendering FreeSWITCH configs"

# ── xml_curl.conf.xml ─────────────────────────────────────────────────────────
log_section "xml_curl.conf.xml"

if [[ ! -f "${XML_CURL_TEMPLATE}" ]]; then
    log_err "Template not found: ${XML_CURL_TEMPLATE}"
    exit 1
fi

cp "${XML_CURL_TEMPLATE}" /tmp/xml_curl.conf.xml

sed -i \
    -e "s|ROUTING_ENGINE_URL_PLACEHOLDER|${ROUTING_SERVICE_URL}|g" \
    -e "s|DIRECTORY_URL_PLACEHOLDER|${DIRECTORY_SERVICE_URL}|g" \
    /tmp/xml_curl.conf.xml

cp /tmp/xml_curl.conf.xml "${XML_CURL_OUTPUT}"
log_ok "xml_curl.conf.xml written" "${XML_CURL_OUTPUT}"
log_kv "Routing Service URL" "${ROUTING_SERVICE_URL}"
log_kv "Directory Service URL" "${DIRECTORY_SERVICE_URL}"

# ── vars.xml ──────────────────────────────────────────────────────────────────
log_section "vars.xml"

if [[ ! -f "${VARS_TEMPLATE}" ]]; then
    log_warn "vars.xml template not found — skipping: ${VARS_TEMPLATE}"
else
    cp "${VARS_TEMPLATE}" /tmp/vars.xml
    sed -i \
        -e "s|MACVLAN_IP_PLACEHOLDER|${MACVLAN_IP}|g" \
        /tmp/vars.xml
    cp /tmp/vars.xml "${VARS_OUTPUT}"
    log_ok "vars.xml written" "${VARS_OUTPUT}"
fi

log_ok "Sofia will bind to Multus IP" "${MACVLAN_IP}"

# =============================================================================
# Runtime summary
# =============================================================================
echo ""
echo "  ── Runtime Configuration Summary"
echo ""
log_kv "Consul KV key"       "${KV_KEY}"
log_kv "Routing Service URL" "${ROUTING_SERVICE_URL}"
log_kv "Directory Service URL" "${DIRECTORY_SERVICE_URL}"
log_kv "Multus IP (Sofia)"   "${MACVLAN_IP}"
log_kv "Pod IP (ignored)"    "${POD_IP}"
log_kv "xml_curl output"     "${XML_CURL_OUTPUT}"
log_kv "vars.xml output"     "${VARS_OUTPUT}"

# =============================================================================
# LAUNCH
# =============================================================================
echo ""
echo "  [5/5] Handing off to FreeSWITCH"
log_info "Sofia status should show: sip:mod_sofia@${MACVLAN_IP}:5060"
log_info "Executing: freeswitch -nonat -nf"
echo ""
log_header "fs-core — FreeSWITCH Starting"
echo ""

exec /usr/local/freeswitch/bin/freeswitch -nonat -nf "$@"
