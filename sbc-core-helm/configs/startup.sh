#!/bin/bash
# =============================================================================
# startup.sh — SBC Core (Kamailio) Pod Entrypoint  [v1.1]
# =============================================================================
# v1.1 changes:
#   - Ordinal-aware interface detection via ORDINAL_PRIVPUB_MAP env var.
#     Format: "priv,pub|priv,pub|..." (one segment per pod ordinal, injected
#     by Helm at render time).
#   - Per-pod enable/disable of private and public interfaces.
#   - POD_ORDINAL derived from POD_NAME (e.g. sbc-core-1 → ordinal 1).
#   - PRIVATE_INTERFACE_COUNT and PUBLIC_INTERFACE_COUNT derived from
#     ORDINAL_PRIVPUB_MAP rather than being hardcoded constants.
#
# Interface assignment inside the pod (fixed convention):
#   net1              → PRIVATE interface   (when privateInterface.enabled)
#   net2..net(1+P)    → PUBLIC interfaces   (when publicInterface.enabled)
#   If privateInterface.enabled=false, net1 = public interface 1.
#
# Placeholders substituted in kamailio.cfg:
#   PRIVATE_MULTUS_IP_1_PLACEHOLDER       → private IP (net1, if private enabled)
#   PUBLIC_MULTUS_IP_1_PLACEHOLDER        → public IP 1
#   PUBLIC_MULTUS_IP_2_PLACEHOLDER        → public IP 2 (if count >= 2)
# =============================================================================
set -e

# =============================================================================
# Logging helpers
# =============================================================================
log_header()  { echo ""; echo "┌─────────────────────────────────────────────────────────────┐"; printf "│  %-61s│\n" "$1"; echo "└─────────────────────────────────────────────────────────────┘"; }
log_ok()      { printf "  ✔  %-40s %s\n" "$1" "${2:-}"; }
log_warn()    { printf "  ⚠  %s\n" "$1"; }
log_err()     { printf "  ✘  %s\n" "$1" >&2; }
log_info()    { printf "  ℹ  %s\n" "$1"; }
log_kv()      { printf "     %-32s %s\n" "$1:" "$2"; }

log_header "SBC Core (Kamailio) — Pod Startup [v1.1]"

CONSUL_URL="https://consul-server.consul.svc.cluster.local:8501"
CONSUL_TOKEN="693c91b6-88d9-87b2-3331-e6025c8f2cb8"
KV_KEY="sbc-core-v1/zone-1/config"

# =============================================================================
# DERIVE POD ORDINAL AND INTERFACE COUNTS
# =============================================================================
# POD_NAME is injected by K8s Downward API (e.g. sbc-core-0, sbc-core-1)
POD_ORDINAL=$(echo "${POD_NAME}" | awk -F'-' '{print $NF}')
log_kv "Pod ordinal" "${POD_ORDINAL}"

# ORDINAL_PRIVPUB_MAP is injected by Helm as "priv,pub|priv,pub|..."
# Example for 2 pods (1 priv + 1 pub each): "1,1|1,1"
# Example for pod-0 with private only:      "1,0|1,1"
ORDINAL_PRIVPUB_MAP="${ORDINAL_PRIVPUB_MAP:-1,1}"
SEGMENT=$(echo "${ORDINAL_PRIVPUB_MAP}" | tr '|' '\n' | sed -n "$((POD_ORDINAL + 1))p")
PRIVATE_INTERFACE_COUNT=$(echo "${SEGMENT}" | cut -d',' -f1)
PUBLIC_INTERFACE_COUNT=$(echo "${SEGMENT}"  | cut -d',' -f2)
TOTAL_INTERFACES=$(( PRIVATE_INTERFACE_COUNT + PUBLIC_INTERFACE_COUNT ))

log_kv "Private interfaces" "${PRIVATE_INTERFACE_COUNT}"
log_kv "Public interfaces"  "${PUBLIC_INTERFACE_COUNT}"
log_kv "Total interfaces"   "${TOTAL_INTERFACES}"

# =============================================================================
# STEP 0 — FIX CLUSTER ROUTES
# =============================================================================
echo ""
echo "  [0/7] Pre-flight: fixing cluster routes via eth0"

ip route add 10.96.0.0/12  via 169.254.1.1 dev eth0 2>/dev/null || true
ip route add 10.244.0.0/16 via 169.254.1.1 dev eth0 2>/dev/null || true
log_ok "Cluster routes restored on eth0"

# =============================================================================
# STEP 1 — FETCH CONFIG BLOB FROM CONSUL KV
# =============================================================================
echo ""
echo "  [1/7] Fetching config blob from Consul KV"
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
echo "  [2/7] Parsing config keys"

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

REQUIRED_VARS=(
    DB_HOST DB_PORT DB_NAME DB_USERNAME DB_PASSWORD
    NATS_HOST NATS_PORT NATS_USERNAME NATS_PASSWORD
    NATS_CA_PATH NATS_SUBJECT NATS_SUBJECT_QUEUE_GROUP
    POD_IPS STARTUP_SLEEP TLS_CONFIG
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

# Assemble NATS_URL from its component parts (the Consul blob stores them
# as separate keys; NATS_URL_PLACEHOLDER in kamailio.cfg needs the full URL).
NATS_URL="nats://${NATS_USERNAME}:${NATS_PASSWORD}@${NATS_HOST}:${NATS_PORT}"

echo ""
echo "  ── Resolved Config"
echo ""
log_kv "Database"     "${DB_USERNAME}@${DB_HOST}:${DB_PORT}/${DB_NAME}"
log_kv "NATS"         "${NATS_USERNAME}@${NATS_HOST}:${NATS_PORT}"
log_kv "NATS Subject" "${NATS_SUBJECT}"
log_kv "NATS Queue"   "${NATS_SUBJECT_QUEUE_GROUP}"
log_kv "TLS Config"   "${TLS_CONFIG}"
log_kv "Pod IPs"      "${POD_IPS}"

# =============================================================================
# STEP 3 — SLEEP FOR MULTUS NIC ATTACHMENT
# =============================================================================
echo ""
echo "  [3/7] Sleeping ${STARTUP_SLEEP}s for Multus NIC attachment"
sleep "${STARTUP_SLEEP:-${SLEEP_BEFORE_START:-5}}"

# =============================================================================
# STEP 4 — DETECT MULTUS IPs (ordinal-aware, per-pod interface counts)
# =============================================================================
echo ""
echo "  [4/7] Detecting Multus IPs (ordinal=${POD_ORDINAL})"

get_iface_ip() {
    local iface="$1"
    ip -4 addr show "${iface}" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -1
}

wait_for_ip() {
    local iface="$1" ip=""
    for ((i = 1; i <= 30; i++)); do
        ip=$(get_iface_ip "${iface}")
        if [[ -n "${ip}" ]]; then
            echo "${ip}"
            return 0
        fi
        log_info "Attempt ${i}/30 — ${iface} not ready, waiting 2s..."
        sleep 2
    done
    return 1
}

declare -a PUBLIC_IPS=()
declare -a PRIVATE_IPS=()

NET_IDX=1   # increments across both private and public interfaces

# ── Private interfaces (net1..net<PRIVATE_INTERFACE_COUNT>) ────────────────
if [[ "${PRIVATE_INTERFACE_COUNT}" -gt 0 ]]; then
    echo ""
    echo "  ── Private IP Summary"
    for ((n = 1; n <= PRIVATE_INTERFACE_COUNT; n++)); do
        IFACE="net${NET_IDX}"
        PRIV_IP=$(wait_for_ip "${IFACE}") || {
            log_err "${IFACE} (private-${n}) did not get an IP within 60s."
            log_err "Check NetworkAttachmentDefinition for the private interface."
            exit 1
        }
        PRIVATE_IPS+=("${PRIV_IP}")
        export "PRIVATE_MULTUS_IP_${n}"="${PRIV_IP}"
        log_ok "PRIVATE_MULTUS_IP_${n} (${IFACE})" "${PRIV_IP}"
        NET_IDX=$(( NET_IDX + 1 ))
    done
    # Convenience alias
    PRIVATE_MULTUS_IP="${PRIVATE_IPS[0]}"
fi

# ── Public interfaces (net<PRIVATE+1>..net<TOTAL>) ─────────────────────────
if [[ "${PUBLIC_INTERFACE_COUNT}" -gt 0 ]]; then
    echo ""
    echo "  ── Public IP Summary"
    for ((n = 1; n <= PUBLIC_INTERFACE_COUNT; n++)); do
        IFACE="net${NET_IDX}"
        PUB_IP=$(wait_for_ip "${IFACE}") || {
            log_err "${IFACE} (public-${n}) did not get an IP within 60s."
            log_err "Check NetworkAttachmentDefinition for public interface ${n}."
            exit 1
        }
        PUBLIC_IPS+=("${PUB_IP}")
        export "PUBLIC_MULTUS_IP_${n}"="${PUB_IP}"
        log_ok "PUBLIC_MULTUS_IP_${n} (${IFACE})" "${PUB_IP}"
        NET_IDX=$(( NET_IDX + 1 ))
    done
    # Convenience alias
    PUBLIC_MULTUS_IP="${PUBLIC_IPS[0]}"
fi

# =============================================================================
# STEP 5 — BUILD DMQ PEER LIST (uses PUBLIC IPs only)
# =============================================================================
echo ""
echo "  [5/7] Building DMQ peer list from PUBLIC IPs"

read -ra POD_IPS_ARR <<< "${POD_IPS}"
log_kv "Expected Pod IPs" "${POD_IPS}"

DMQ_PEER_LIST=""
for ip in "${POD_IPS_ARR[@]}"; do
    IS_SELF=0
    # Check against all of this pod's own IPs (both private and public) so the
    # self-exclusion works regardless of which IP family POD_IPS lists.
    for self_ip in "${PRIVATE_IPS[@]}" "${PUBLIC_IPS[@]}"; do
        [[ "${ip}" == "${self_ip}" ]] && IS_SELF=1 && break
    done
    [[ "${IS_SELF}" -eq 1 ]] && continue
    DMQ_PEER_LIST+="${DMQ_PEER_LIST:+;}sip:${ip}:5062"
done

[[ -z "${DMQ_PEER_LIST}" ]] && DMQ_PEER_LIST="sip:127.0.0.1:5062"
log_ok "DMQ peers" "${DMQ_PEER_LIST}"

# =============================================================================
# STEP 6 — RENDER kamailio.cfg FROM TEMPLATE
# =============================================================================
echo ""
echo "  [6/7] Rendering kamailio.cfg"

TEMPLATE="/etc/kamailio/kamailio.cfg.template"
RENDERED="/etc/kamailio/kamailio.cfg"

if [[ ! -f "${TEMPLATE}" ]]; then
    log_err "Template not found: ${TEMPLATE}"
    exit 1
fi

cp "${TEMPLATE}" /tmp/kamailio.cfg

# Standard non-IP substitutions
sed -i \
    -e "s|DB_HOST_PLACEHOLDER|${DB_HOST}|g" \
    -e "s|DB_PORT_PLACEHOLDER|${DB_PORT}|g" \
    -e "s|DB_NAME_PLACEHOLDER|${DB_NAME}|g" \
    -e "s|DB_USER_PLACEHOLDER|${DB_USERNAME}|g" \
    -e "s|DB_PASSWORD_PLACEHOLDER|${DB_PASSWORD}|g" \
    -e "s|NATS_URL_PLACEHOLDER|${NATS_URL}|g" \
    -e "s|NATS_CA_PATH_PLACEHOLDER|${NATS_CA_PATH}|g" \
    -e "s|NATS_SUBJECT_PLACEHOLDER|${NATS_SUBJECT}|g" \
    -e "s|NATS_SUBJECT_QUEUE_PLACEHOLDER|${NATS_SUBJECT_QUEUE_GROUP}|g" \
    -e "s|TLS_CONFIG_PLACEHOLDER|${TLS_CONFIG}|g" \
    -e "s|DMQ_PEERS_PLACEHOLDER|${DMQ_PEER_LIST}|g" \
    /tmp/kamailio.cfg

# Private IP substitutions
for ((n = 1; n <= PRIVATE_INTERFACE_COUNT; n++)); do
    ip_var="PRIVATE_MULTUS_IP_${n}"
    sed -i "s|PRIVATE_MULTUS_IP_${n}_PLACEHOLDER|${!ip_var}|g" /tmp/kamailio.cfg
done

# Public IP substitutions
for ((n = 1; n <= PUBLIC_INTERFACE_COUNT; n++)); do
    ip_var="PUBLIC_MULTUS_IP_${n}"
    sed -i "s|PUBLIC_MULTUS_IP_${n}_PLACEHOLDER|${!ip_var}|g" /tmp/kamailio.cfg
done

cp /tmp/kamailio.cfg "${RENDERED}"
log_ok "kamailio.cfg rendered" "${RENDERED}"

echo ""
log_info "Validating rendered config..."

VALIDATION_LOG=$(mktemp /tmp/kamailio-validate.XXXXXX)
set +e
/usr/local/sbin/kamailio -f "${RENDERED}" -c >"${VALIDATION_LOG}" 2>&1
VALIDATION_EXIT=$?
set -e

ERRORS=$(grep -iE "ERROR|CRITICAL|cannot|failed|invalid|syntax|unexpected|unknown|missing" \
         "${VALIDATION_LOG}" | grep -v "qm_malloc\|qm_free\|q_malloc\|alloc'ed" || true)

if [[ "${VALIDATION_EXIT}" -ne 0 ]]; then
    log_err "Config validation failed (exit ${VALIDATION_EXIT}) — relevant output:"
    echo ""
    if [[ -n "${ERRORS}" ]]; then
        echo "${ERRORS}" | while IFS= read -r line; do
            log_err "  ${line}"
        done
    else
        log_err "  (no ERROR lines matched filter — showing last 40 lines)"
        tail -40 "${VALIDATION_LOG}" | while IFS= read -r line; do
            printf "     %s\n" "${line}"
        done
    fi
    echo ""
    log_err "Fix the template and redeploy. Full log: ${VALIDATION_LOG}"
    exit 1
fi

rm -f "${VALIDATION_LOG}"
log_ok "Config is valid"

# =============================================================================
# Runtime summary
# =============================================================================
echo ""
echo "  ── Runtime Configuration Summary (ordinal=${POD_ORDINAL})"
echo ""
log_kv "Pod ordinal"            "${POD_ORDINAL}"
log_kv "Private iface count"   "${PRIVATE_INTERFACE_COUNT}"
log_kv "Public iface count"    "${PUBLIC_INTERFACE_COUNT}"
for ((n = 1; n <= PRIVATE_INTERFACE_COUNT; n++)); do
    ip_var="PRIVATE_MULTUS_IP_${n}"
    log_kv "PRIVATE_MULTUS_IP_${n}" "${!ip_var}  [→ PRIVATE_MULTUS_IP_${n}_PLACEHOLDER]"
done
for ((n = 1; n <= PUBLIC_INTERFACE_COUNT; n++)); do
    ip_var="PUBLIC_MULTUS_IP_${n}"
    net_n=$(( PRIVATE_INTERFACE_COUNT + n ))
    log_kv "PUBLIC_MULTUS_IP_${n} (net${net_n})" "${!ip_var}  [→ PUBLIC_MULTUS_IP_${n}_PLACEHOLDER]"
done
log_kv "DMQ peers"              "${DMQ_PEER_LIST}"
log_kv "Database"               "${DB_USERNAME}@${DB_HOST}:${DB_PORT}/${DB_NAME}"
log_kv "NATS URL"               "${NATS_URL}"
log_kv "NATS Subject"           "${NATS_SUBJECT}"
log_kv "TLS Config"             "${TLS_CONFIG}"

# =============================================================================
# STEP 7 — LAUNCH KAMAILIO
# =============================================================================
echo ""
echo "  [7/7] Handing off to Kamailio"
log_info "Executing: kamailio -f ${RENDERED} -DD -E"
echo ""
log_header "SBC Core — Kamailio Starting"
echo ""

mkdir -p /run/kamailio /var/run/kamailio
exec /usr/local/sbin/kamailio -f "${RENDERED}" -DD -E
