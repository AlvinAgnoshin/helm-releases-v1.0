#!/bin/sh
# =============================================================================
# startup.sh — ACD Service Pod Entrypoint
# Pure POSIX sh — node:alpine image (has wget, NOT curl)
# =============================================================================

PREFIX="acd-service"

# =============================================================================
# PRE-FLIGHT — Fix routes and DNS inside THIS container
# =============================================================================
echo "[0/3] Pre-flight: fixing routes and DNS..."
ip route add 10.96.0.0/12  via 169.254.1.1 dev eth0 2>/dev/null || true
ip route add 10.244.0.0/16 via 169.254.1.1 dev eth0 2>/dev/null || true
echo "      ✓ Routes fixed (cluster CIDRs via eth0)"
printf 'nameserver 10.96.0.10\nsearch freeswitch.svc.cluster.local svc.cluster.local cluster.local\noptions ndots:5\n' > /etc/resolv.conf
echo "      ✓ DNS restored (CoreDNS: 10.96.0.10)"

echo "================================================================="
echo " ACD Service — Startup"
echo " Pod: ${POD_NAME:-unknown}"
echo " Consul: ${CONSUL_URL}"
echo "================================================================="

CONSUL_URL="https://consul-server.consul.svc.cluster.local:8501"
CONSUL_TOKEN="693c91b6-88d9-87b2-3331-e6025c8f2cb8"


# =============================================================================
# consul_get KEY VARNAME
# Uses wget (available in node:alpine) instead of curl
# Exits immediately if key is missing or empty
# =============================================================================
consul_get() {
    _key="${PREFIX}/${1}"
    _varname="${2}"

    _val=$(wget -qO- \
        --no-check-certificate \
        --timeout=10 \
        --header="X-Consul-Token: ${CONSUL_TOKEN}" \
        "${CONSUL_URL}/v1/kv/${_key}?raw" 2>/dev/null) || true

    if [ -z "${_val}" ]; then
        echo "  ✗ MISSING: ${_key}" >&2
        echo "  → Populate this Consul key then restart the pod." >&2
        exit 1
    fi

    export "${_varname}=${_val}"
    echo "  ✓ ${_key}"
}

# =============================================================================
# BLOCK 1 — FETCH ALL VALUES FROM CONSUL
# =============================================================================
echo ""
echo "[1/3] Fetching config from Consul (${PREFIX}/)"
echo ""

# NATS
consul_get "nats/servers"                 NATS_SERVERS
consul_get "nats/user"                    NATS_USER
consul_get "nats/password"                NATS_PASS
consul_get "nats/tls_reject_unauthorized" NATS_TLS_REJECT_UNAUTHORIZED
consul_get "nats/esl/stream"              ELS_STREAM
consul_get "nats/esl/consumer"            ESL_CONSUMER
consul_get "nats/esl/subject_req"         ESL_SUBJECT
consul_get "nats/esl/subject_res"         ESL_SUBJECT_RES
consul_get "nats/workspace/stream"        WORKSPACE_STREAM
consul_get "nats/workspace/consumer"      WORKSPACE_CONSUMER
consul_get "nats/workspace/subject_req"   WORKSPACE_SUBJECT
consul_get "nats/workspace/subject_res"   WORKSPACE_SUBJECT_RES
consul_get "nats/admin/stream"            CCADMIN_STREAM
consul_get "nats/admin/consumer"          CCADMIN_CONSUMER
consul_get "nats/admin/subject_req"       CCADMIN_SUBJECT
consul_get "nats/admin/subject_res"       CCADMIN_SUBJECT_RES

# Redis
consul_get "redis/host"                   REDIS_HOST
consul_get "redis/port"                   REDIS_PORT
consul_get "redis/username"               REDIS_USERNAME
consul_get "redis/password"               REDIS_PASSWORD
consul_get "redis/timeout"		  REDIS_CONNECT_TIMEOUT

# MySQL
consul_get "mysql/host"                   MYSQL_HOST
consul_get "mysql/port"                   MYSQL_PORT
consul_get "mysql/user"                   MYSQL_USER
consul_get "mysql/password"               MYSQL_PASSWORD
consul_get "mysql/database"               MYSQL_DATABASE
consul_get "mysql/url"                    MYSQL_URL
consul_get "mysql/pool_limit"             MYSQL_POOL_LIMIT
consul_get "mysql/pool_min"               MYSQL_POOL_MIN
consul_get "mysql/pool_max"               MYSQL_POOL_MAX
consul_get "mysql/pool_idle_timeout"      MYSQL_POOL_IDLE_TIMEOUT
consul_get "mysql/queue_limit"            MYSQL_QUEUE_LIMIT
consul_get "mysql/acquire_timeout"        MYSQL_ACQUIRE_TIMEOUT
consul_get "mysql/query_timeout"          MYSQL_QUERY_TIMEOUT
consul_get "mysql/connect_timeout"        MYSQL_CONNECT_TIMEOUT
consul_get "mysql/retry_attempts"         MYSQL_RETRY_ATTEMPTS
consul_get "mysql/retry_delay"            MYSQL_RETRY_DELAY

# App
consul_get "app/port"                     APP_PORT

# Metrics
consul_get "metrics/agent_prefix"         AGENT_METRICS_PREFIX
consul_get "metrics/skill_prefix"         SKILL_METRICS_PREFIX
consul_get "metrics/agent_hash_prefix"    AGENT_HASH_PREFIX
consul_get "metrics/skill_hash_prefix"    SKILL_HASH_PREFIX

# Logging
consul_get "log/file_enabled"             LOG_FILE_ENABLED
consul_get "log/dir"                      LOG_DIR
consul_get "log/level"                    LOG_LEVEL
consul_get "log/types"                    LOG_TYPES
consul_get "log/types_disable"            LOG_TYPES_DISABLE
consul_get "log/console"                  LOG_CONSOLE

# Revoke reasons
consul_get "revoke_reason/000"            REVOKE_000
consul_get "revoke_reason/001"            REVOKE_001
consul_get "revoke_reason/002"            REVOKE_002
consul_get "revoke_reason/003"            REVOKE_003

echo ""
echo "  All keys resolved ✓"

# =============================================================================
# BLOCK 2 — WRITE /app/.env
# =============================================================================
echo ""
echo "[2/3] Writing /app/.env"

printf '# Auto-generated by startup.sh — DO NOT EDIT\n'          > /app/.env
printf '# Consul KV prefix: %s/\n' "${PREFIX}"                  >> /app/.env
printf '# Pod: %s\n\n' "${POD_NAME:-unknown}"                   >> /app/.env

printf 'NATS_SERVERS=%s\n'                 "${NATS_SERVERS}"                >> /app/.env
printf 'NATS_USER=%s\n'                    "${NATS_USER}"                   >> /app/.env
printf 'NATS_PASS=%s\n'                    "${NATS_PASS}"                   >> /app/.env
printf 'NATS_TLS_REJECT_UNAUTHORIZED=%s\n' "${NATS_TLS_REJECT_UNAUTHORIZED}" >> /app/.env
printf 'ELS_STREAM=%s\n'                   "${ELS_STREAM}"                  >> /app/.env
printf 'ESL_CONSUMER=%s\n'                 "${ESL_CONSUMER}"                >> /app/.env
printf 'ESL_SUBJECT=%s\n'                  "${ESL_SUBJECT}"                 >> /app/.env
printf 'ESL_SUBJECT_RES=%s\n'              "${ESL_SUBJECT_RES}"             >> /app/.env
printf 'WORKSPACE_STREAM=%s\n'             "${WORKSPACE_STREAM}"            >> /app/.env
printf 'WORKSPACE_CONSUMER=%s\n'           "${WORKSPACE_CONSUMER}"          >> /app/.env
printf 'WORKSPACE_SUBJECT=%s\n'            "${WORKSPACE_SUBJECT}"           >> /app/.env
printf 'WORKSPACE_SUBJECT_RES=%s\n'        "${WORKSPACE_SUBJECT_RES}"       >> /app/.env
printf 'CCADMIN_STREAM=%s\n'               "${CCADMIN_STREAM}"              >> /app/.env
printf 'CCADMIN_CONSUMER=%s\n'             "${CCADMIN_CONSUMER}"            >> /app/.env
printf 'CCADMIN_SUBJECT=%s\n'              "${CCADMIN_SUBJECT}"             >> /app/.env
printf 'CCADMIN_SUBJECT_RES=%s\n'          "${CCADMIN_SUBJECT_RES}"         >> /app/.env
printf 'REDIS_HOST=%s\n'                   "${REDIS_HOST}"                  >> /app/.env
printf 'REDIS_PORT=%s\n'                   "${REDIS_PORT}"                  >> /app/.env
printf 'REDIS_USERNAME=%s\n'               "${REDIS_USERNAME}"              >> /app/.env
printf 'REDIS_PASSWORD=%s\n'               "${REDIS_PASSWORD}"              >> /app/.env
printf 'REDIS_CONNECT_TIMEOUT=%s\n'        "${REDIS_CONNECT_TIMEOUT}"       >> /app/.env
printf 'MYSQL_HOST=%s\n'                   "${MYSQL_HOST}"                  >> /app/.env
printf 'MYSQL_PORT=%s\n'                   "${MYSQL_PORT}"                  >> /app/.env
printf 'MYSQL_USER=%s\n'                   "${MYSQL_USER}"                  >> /app/.env
printf 'MYSQL_PASSWORD=%s\n'               "${MYSQL_PASSWORD}"              >> /app/.env
printf 'MYSQL_DATABASE=%s\n'               "${MYSQL_DATABASE}"              >> /app/.env
printf 'MYSQL_URL=%s\n'                    "${MYSQL_URL}"                   >> /app/.env
printf 'MYSQL_POOL_LIMIT=%s\n'             "${MYSQL_POOL_LIMIT}"            >> /app/.env
printf 'MYSQL_POOL_MIN=%s\n'               "${MYSQL_POOL_MIN}"              >> /app/.env
printf 'MYSQL_POOL_MAX=%s\n'               "${MYSQL_POOL_MAX}"              >> /app/.env
printf 'MYSQL_POOL_IDLE_TIMEOUT=%s\n'      "${MYSQL_POOL_IDLE_TIMEOUT}"     >> /app/.env
printf 'MYSQL_QUEUE_LIMIT=%s\n'            "${MYSQL_QUEUE_LIMIT}"           >> /app/.env
printf 'MYSQL_ACQUIRE_TIMEOUT=%s\n'        "${MYSQL_ACQUIRE_TIMEOUT}"       >> /app/.env
printf 'MYSQL_QUERY_TIMEOUT=%s\n'          "${MYSQL_QUERY_TIMEOUT}"         >> /app/.env
printf 'MYSQL_CONNECT_TIMEOUT=%s\n'        "${MYSQL_CONNECT_TIMEOUT}"       >> /app/.env
printf 'MYSQL_RETRY_ATTEMPTS=%s\n'         "${MYSQL_RETRY_ATTEMPTS}"        >> /app/.env
printf 'MYSQL_RETRY_DELAY=%s\n'            "${MYSQL_RETRY_DELAY}"           >> /app/.env
printf 'PORT=%s\n'                         "${APP_PORT}"                    >> /app/.env
printf 'AGENT_METRICS_PREFIX=%s\n'         "${AGENT_METRICS_PREFIX}"        >> /app/.env
printf 'SKILL_METRICS_PREFIX=%s\n'         "${SKILL_METRICS_PREFIX}"        >> /app/.env
printf 'AGENT_HASH_PREFIX=%s\n'            "${AGENT_HASH_PREFIX}"           >> /app/.env
printf 'SKILL_HASH_PREFIX=%s\n'            "${SKILL_HASH_PREFIX}"           >> /app/.env
printf 'LOG_FILE_ENABLED=%s\n'             "${LOG_FILE_ENABLED}"            >> /app/.env
printf 'LOG_DIR=%s\n'                      "${LOG_DIR}"                     >> /app/.env
printf 'LOG_LEVEL=%s\n'                    "${LOG_LEVEL}"                   >> /app/.env
printf 'LOG_TYPES=%s\n'                    "${LOG_TYPES}"                   >> /app/.env
printf 'LOG_TYPES_DISABLE=%s\n'            "${LOG_TYPES_DISABLE}"           >> /app/.env
printf 'LOG_CONSOLE=%s\n'                  "${LOG_CONSOLE}"                 >> /app/.env
printf 'REVOKE_000=%s\n'                   "${REVOKE_000}"                  >> /app/.env
printf 'REVOKE_001=%s\n'                   "${REVOKE_001}"                  >> /app/.env
printf 'REVOKE_002=%s\n'                   "${REVOKE_002}"                  >> /app/.env
printf 'REVOKE_003=%s\n'                   "${REVOKE_003}"                  >> /app/.env

echo "  /app/.env written ✓"
echo ""
echo "  Summary:"
echo "    NATS   : ${NATS_SERVERS} (user: ${NATS_USER})"
echo "    Redis  : ${REDIS_HOST}:${REDIS_PORT}"
echo "    MySQL  : ${MYSQL_USER}@${MYSQL_HOST}:${MYSQL_PORT}/${MYSQL_DATABASE}"
echo "    Port   : ${APP_PORT}"

# =============================================================================
# BLOCK 3 — LAUNCH ACD SERVICE
# =============================================================================
echo ""
echo "[3/3] Launching ACD Service..."
echo "================================================================="

exec node /app/src/server.js
