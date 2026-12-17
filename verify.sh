#!/usr/bin/env bash
# ==============================================================================
# TaskFlow (SSED-ESE-Mock) Automated DevOps Lab Verification & Grading Framework
# Course: AI316B - Software System Engineering and DevOps
#
# Suites (38 Test Cases | 100 Points):
#   lab1 - Docker Compose Multi-Container Bridge Network & Nginx Reverse Proxy
#   lab2 - Container Registry (localhost:5000 or Cloud) & Local VM Deployment
#   lab3 - Terraform Declarative IaC, Secret Audit & Idempotency
#   lab4 - Kubernetes Manifests, Deployment, Service & Pod Chaos Self-Healing
#   lab5 - Helm Chart Parameterization & Full Ephemeral Lifecycle Pipeline
#   lab6 - Prometheus Metrics/Alerts & Grafana Datasource/Dashboard API Audit
#
# Dependencies: bash>=4.3, curl, jq, docker, kubectl, helm, terraform
# ==============================================================================

set -uo pipefail

# ------------------------------------------------------------------------------
# 1. GLOBAL CONFIGURATION & DEFAULTS (Overridable via verify.env or CLI flags)
# ------------------------------------------------------------------------------
readonly SCRIPT_VERSION="2.3.0-localhost"
readonly RUN_ID="ssed-verify-$(date +%Y%m%d-%H%M%S)"
TMP_DIR="$(mktemp -d "/tmp/${RUN_ID}.XXXXXX")" || { echo "mktemp failed" >&2; exit 2; }
readonly TMP_DIR

TARGET_SUITES="all"
CONFIG_FILE=""
STRICT_MODE=false
ALLOW_DESTRUCTIVE=false
VERBOSE=false
TEST_TIMEOUT=90
JSON_REPORT=""
JUNIT_REPORT=""

# Lab 1 defaults
COMPOSE_DIR="./"
COMPOSE_FILE="docker-compose.yml"
FRONTEND_SERVICE="frontend"
BACKEND_SERVICE="backend"
BACKEND_INTERNAL_PORT="3000"
NGINX_URL="http://127.0.0.1:80"
NGINX_API_PATH="/api/"
NGINX_CONTAINER=""

# Lab 2 defaults (Localhost registry + Multipass/VirtualBox VM)
REGISTRY_FRONTEND_IMAGE="localhost:5000/ssed-frontend:1.0.0"
REGISTRY_BACKEND_IMAGE="localhost:5000/ssed-backend:1.0.0"
VM_PUBLIC_IP=""
VM_WEB_PORT="80"
VM_RESTRICTED_PORTS="3000,3001,5432,6379"
VM_SSH_USER="ubuntu"
VM_SSH_KEY=""

# Lab 3 defaults
TF_DIR="./terraform"
TF_EXPECT_DESTROYED=false
TF_DESTROY_LOG="./terraform/destroy.log"

# Lab 4 defaults
K8S_MANIFEST_DIR="./k8s"
K8S_NAMESPACE="default"
K8S_DEPLOYMENT_NAME="ssed-frontend"
K8S_SERVICE_NAME="ssed-frontend-svc"
K8S_BACKEND_SERVICE_NAME="ssed-backend-svc"
K8S_MIN_REPLICAS=3
K8S_SERVICE_URL=""

# Lab 5 defaults
HELM_CHART_DIR="./helm/ssed-makeup"
HELM_RELEASE_NAME="ssed-release"
HELM_NAMESPACE="default"
HELM_V1_TAG="1.0.0"
HELM_V2_TAG="2.0.0"
HELM_IMAGE_TAG_KEY="image.tag"
HELM_REPLICAS_KEY="replicaCount"
HELM_PORT_KEY="service.port"

# Lab 6 defaults
PROMETHEUS_URL="http://127.0.0.1:9090"
PROM_RULES_FILE="./monitoring/alerts.yml"
GRAFANA_URL="http://127.0.0.1:3000"
GRAFANA_USER="admin"
GRAFANA_PASS="admin"
GRAFANA_API_TOKEN=""
REQUIRE_FIRING_ALERT=false

# ------------------------------------------------------------------------------
# 2. RUNTIME STATE, COLORS & CLEANUP TRAPS
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[0;31m'; C_GRN=$'\033[0;32m'; C_YLW=$'\033[0;33m'
  C_BLU=$'\033[0;34m'; C_CYN=$'\033[0;36m'; C_DIM=$'\033[2m'
  C_BLD=$'\033[1m';    C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""; C_CYN=""; C_DIM=""; C_BLD=""; C_RST=""
fi

declare -a RES_ID=() RES_SUITE=() RES_NAME=() RES_STATUS=() RES_POINTS=() RES_MAX=() RES_MS=() RES_MSG=()
CURRENT_TEST_PID=""

TOTAL_PASSED=0
TOTAL_FAILED=0
TOTAL_SKIPPED=0
POINTS_EARNED=0
POINTS_POSSIBLE=0

# Kill a process and all of its descendants
kill_tree() {
  local pid="$1" child
  for child in $(pgrep -P "$pid" 2>/dev/null); do
    kill_tree "$child"
  done
  kill -9 "$pid" 2>/dev/null || true
}

cleanup() {
  [[ -n "$CURRENT_TEST_PID" ]] && kill_tree "$CURRENT_TEST_PID"
  # Tests run in subshells, so the sandbox namespace is tracked through a file
  if [[ -f "${TMP_DIR}/helm_sandbox_ns" ]]; then
    kubectl delete namespace "$(cat "${TMP_DIR}/helm_sandbox_ns")" \
      --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------------------------------------------
# 3. UTILITY, ASSERTION & TEST EXECUTION ENGINE
# ------------------------------------------------------------------------------
now_ms() {
  if date +%s%3N 2>/dev/null | grep -qE '^[0-9]+$'; then
    date +%s%3N
  else
    echo $(( $(date +%s) * 1000 ))
  fi
}

log_info()  { printf "%s[INFO]%s  %s\n" "$C_CYN" "$C_RST" "$*"; }
log_warn()  { printf "%s[WARN]%s  %s\n" "$C_YLW" "$C_RST" "$*"; }
log_suite() { printf "\n%s%s======================================================================%s\n%s%s  %s%s\n%s%s======================================================================%s\n" \
              "$C_BLD" "$C_BLU" "$C_RST" "$C_BLD" "$C_BLU" "$*" "$C_RST" "$C_BLD" "$C_BLU" "$C_RST"; }

has_cmd() { command -v "$1" >/dev/null 2>&1; }

fail() { echo "ASSERTION FAILED: $*" >&2; exit 1; }
skip() { echo "SKIPPED: $*" >&2; exit 77; }

compose() { docker compose -f "${COMPOSE_DIR%/}/${COMPOSE_FILE}" "$@"; }

assert_non_empty() {
  local val="$1" msg="${2:-Expected non-empty value}"
  [[ -n "$val" ]] || fail "$msg"
}

assert_eq() {
  local actual="$1" expected="$2" msg="${3:-Values not equal}"
  [[ "$actual" == "$expected" ]] || fail "$msg (expected='$expected', actual='$actual')"
}

assert_ge() {
  local actual="$1" min="$2" msg="${3:-Value below minimum}"
  [[ "$actual" =~ ^[0-9]+$ ]] || fail "$msg (actual='$actual' is not an integer)"
  (( actual >= min )) || fail "$msg (expected >= $min, actual=$actual)"
}

assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-Substring not found}"
  grep -Fq -- "$needle" <<<"$haystack" || fail "$msg (missing: '$needle')"
}

assert_regex() {
  local text="$1" pattern="$2" msg="${3:-Regex mismatch}"
  grep -Eq -- "$pattern" <<<"$text" || fail "$msg (pattern: '$pattern')"
}

assert_http_status() {
  local url="$1" expected_regex="$2" timeout_sec="${3:-10}"
  local code
  code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time "$timeout_sec" "$url" 2>/dev/null) || true
  [[ "$code" =~ ^($expected_regex)$ ]] || fail "HTTP check failed for $url (expected regex=$expected_regex, got=${code:-000})"
}

port_open() {
  timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

assert_port_closed() {
  local host="$1" port="$2"
  if port_open "$host" "$port"; then
    fail "Security violation: restricted port ${host}:${port} is externally OPEN"
  fi
}

run_tc() {
  local id="$1" suite="$2" pts="$3" desc="$4" fn="$5"
  local out_file="${TMP_DIR}/${id}.log"
  local start_t end_t dur rc=0 status earned=0 detail=""

  POINTS_POSSIBLE=$((POINTS_POSSIBLE + pts))
  start_t=$(now_ms)

  (
    set -uo pipefail
    "$fn"
  ) >"$out_file" 2>&1 &
  CURRENT_TEST_PID=$!

  local deadline=$((SECONDS + TEST_TIMEOUT))
  while kill -0 "$CURRENT_TEST_PID" 2>/dev/null; do
    if (( SECONDS >= deadline )); then
      kill_tree "$CURRENT_TEST_PID"
      echo "TIMEOUT after ${TEST_TIMEOUT}s" >>"$out_file"
      rc=124
      break
    fi
    sleep 0.2
  done
  if (( rc == 0 )); then
    wait "$CURRENT_TEST_PID" || rc=$?
  else
    wait "$CURRENT_TEST_PID" 2>/dev/null || true
  fi
  CURRENT_TEST_PID=""

  end_t=$(now_ms)
  dur=$((end_t - start_t))

  if (( rc == 0 )); then
    status="PASS"
    earned="$pts"
    TOTAL_PASSED=$((TOTAL_PASSED + 1))
    POINTS_EARNED=$((POINTS_EARNED + pts))
    detail=$(tail -n 1 "$out_file" | tr -d '\r')
    printf "  %s[PASS]%s %-6s (%2d/%2d pts | %5dms) %s\n" "$C_GRN" "$C_RST" "$id" "$earned" "$pts" "$dur" "$desc"
  elif (( rc == 77 )); then
    status="SKIP"
    TOTAL_SKIPPED=$((TOTAL_SKIPPED + 1))
    detail=$(tail -n 1 "$out_file" | tr -d '\r')
    printf "  %s[SKIP]%s %-6s ( 0/%2d pts | %5dms) %s -> %s\n" "$C_YLW" "$C_RST" "$id" "$pts" "$dur" "$desc" "$detail"
  else
    status="FAIL"
    TOTAL_FAILED=$((TOTAL_FAILED + 1))
    detail=$(tail -n 3 "$out_file" | tr '\n' ' ' | tr -d '\r')
    printf "  %s[FAIL]%s %-6s ( 0/%2d pts | %5dms) %s\n" "$C_RED" "$C_RST" "$id" "$pts" "$dur" "$desc"
    printf "         %s↳ %s%s\n" "$C_DIM" "$detail" "$C_RST"
  fi

  if [[ "$VERBOSE" == true && -s "$out_file" ]]; then
    sed 's/^/         | /' "$out_file"
  fi

  RES_ID+=("$id"); RES_SUITE+=("$suite"); RES_NAME+=("$desc")
  RES_STATUS+=("$status"); RES_POINTS+=("$earned"); RES_MAX+=("$pts")
  RES_MS+=("$dur"); RES_MSG+=("$detail")
}

# ==============================================================================
# SUITE 1: LAB 1 — DOCKER COMPOSE, USER-DEFINED BRIDGE & NGINX REVERSE PROXY
# ==============================================================================
tc1_1_dockerfiles_audit() {
  local files
  files=$(find "$COMPOSE_DIR" -maxdepth 3 -type f -name "Dockerfile*" -not -path "*/node_modules/*" 2>/dev/null)
  local count
  count=$(grep -c . <<<"$files" || true)
  assert_ge "$count" 2 "Expected at least 2 Dockerfiles (frontend and backend)"

  while IFS= read -r df; do
    [[ -z "$df" ]] && continue
    local df_clean
    df_clean=$(tr -d '\r' < "$df")
    assert_regex "$df_clean" '^FROM[[:space:]]+[^[:space:]]+' "Missing FROM instruction in $df"
    if [[ "$STRICT_MODE" == true ]]; then
      local stages image
      stages=$(awk 'toupper($1)=="FROM" { for (i=2;i<NF;i++) if (toupper($i)=="AS") print $(i+1) }' <<<"$df_clean")
      while IFS= read -r image; do
        [[ -z "$image" || "$image" == "scratch" || "$image" == *@sha256:* ]] && continue
        grep -Fxq -- "$image" <<<"$stages" && continue
        if [[ "${image##*/}" != *:* || "$image" == *:latest ]]; then
          fail "Strict mode violation: unpinned or ':latest' base image '$image' in $df"
        fi
      done < <(awk 'toupper($1)=="FROM" { i=2; while ($i ~ /^--/) i++; print $i }' <<<"$df_clean")
    fi
  done <<<"$files"
  echo "Verified $count Dockerfiles"
}

tc1_2_compose_syntax_and_network_ast() {
  has_cmd docker && has_cmd jq || skip "docker or jq not installed"
  local cfg_path="${COMPOSE_DIR%/}/${COMPOSE_FILE}"
  [[ -f "$cfg_path" ]] || fail "Compose file not found: $cfg_path"

  local cfg_json
  cfg_json=$(compose config --format json 2>"${TMP_DIR}/compose.err") \
    || fail "Invalid docker compose syntax: $(cat "${TMP_DIR}/compose.err")"

  local bridge_nets
  bridge_nets=$(jq -r '.networks // {} | to_entries[] | select((.value.driver // "bridge") == "bridge") | .key' <<<"$cfg_json")
  assert_non_empty "$bridge_nets" "No top-level network with driver: bridge defined"

  local shared_net="" net
  while IFS= read -r net; do
    # A service's network entry is usually null, so test for the key itself
    if jq -e --arg f "$FRONTEND_SERVICE" --arg b "$BACKEND_SERVICE" --arg n "$net" \
        '((.services[$f].networks // {}) | has($n)) and ((.services[$b].networks // {}) | has($n))' \
        <<<"$cfg_json" >/dev/null; then
      shared_net="$net"
      break
    fi
  done <<<"$bridge_nets"
  assert_non_empty "$shared_net" "Services '$FRONTEND_SERVICE' and '$BACKEND_SERVICE' do not share a user-defined bridge network"

  local dep_ok restart_fe restart_be
  dep_ok=$(jq -r --arg f "$FRONTEND_SERVICE" --arg b "$BACKEND_SERVICE" '
    (.services[$f].depends_on // {}) as $d |
    if ($d | type) == "array" then ($d | index($b) != null)
    else ($d[$b] != null) end' <<<"$cfg_json")
  assert_eq "$dep_ok" "true" "'$FRONTEND_SERVICE' must declare depends_on '$BACKEND_SERVICE'"

  restart_fe=$(jq -r --arg f "$FRONTEND_SERVICE" '.services[$f].restart // ""' <<<"$cfg_json")
  restart_be=$(jq -r --arg b "$BACKEND_SERVICE" '.services[$b].restart // ""' <<<"$cfg_json")
  assert_non_empty "$restart_fe" "Missing restart policy on $FRONTEND_SERVICE"
  assert_non_empty "$restart_be" "Missing restart policy on $BACKEND_SERVICE"

  echo "Shared bridge network='$shared_net', depends_on & restart verified"
}

tc1_3_compose_backend_port_isolation_static() {
  has_cmd docker && has_cmd jq || skip "docker or jq not installed"
  local cfg_json published_count
  cfg_json=$(compose config --format json 2>/dev/null) || fail "docker compose config failed"
  jq -e --arg b "$BACKEND_SERVICE" '.services[$b] != null' <<<"$cfg_json" >/dev/null \
    || fail "Service '$BACKEND_SERVICE' not found in Compose file"
  published_count=$(jq -r --arg b "$BACKEND_SERVICE" '(.services[$b].ports // []) | length' <<<"$cfg_json")
  assert_eq "$published_count" "0" "Backend service '$BACKEND_SERVICE' must NOT publish host ports (found $published_count)"
  echo "Backend has 0 host-published ports in Compose AST"
}

tc1_4_containers_running_and_stable() {
  has_cmd docker && has_cmd jq || skip "docker or jq not installed"
  local fe_cid be_cid
  fe_cid=$(compose ps -q "$FRONTEND_SERVICE")
  be_cid=$(compose ps -q "$BACKEND_SERVICE")
  assert_non_empty "$fe_cid" "Frontend container is not running"
  assert_non_empty "$be_cid" "Backend container is not running"

  local cid state restarts
  for cid in $fe_cid $be_cid; do
    state=$(docker inspect -f '{{.State.Status}}' "$cid")
    restarts=$(docker inspect -f '{{.RestartCount}}' "$cid")
    assert_eq "$state" "running" "Container $cid is not running"
    assert_eq "$restarts" "0" "Container $cid experienced crash-loop restarts ($restarts)"
  done
  echo "Both frontend and backend are running with 0 restarts"
}

tc1_5_runtime_custom_bridge_inspection() {
  has_cmd docker && has_cmd jq || skip "docker or jq not installed"
  local fe_cid be_cid
  fe_cid=$(compose ps -q "$FRONTEND_SERVICE" | head -n 1)
  be_cid=$(compose ps -q "$BACKEND_SERVICE" | head -n 1)
  assert_non_empty "$fe_cid" "Frontend container missing"
  assert_non_empty "$be_cid" "Backend container missing"

  local fe_nets be_nets common_net
  fe_nets=$(docker inspect "$fe_cid" | jq -r '.[0].NetworkSettings.Networks | keys[]' | grep -vx "bridge" || true)
  be_nets=$(docker inspect "$be_cid" | jq -r '.[0].NetworkSettings.Networks | keys[]' | grep -vx "bridge" || true)
  common_net=$(comm -12 <(sort <<<"$fe_nets") <(sort <<<"$be_nets") | head -n 1)
  assert_non_empty "$common_net" "Containers do not share a non-default bridge network at runtime"

  local driver
  driver=$(docker network inspect "$common_net" | jq -r '.[0].Driver')
  assert_eq "$driver" "bridge" "Shared network '$common_net' is not using bridge driver"
  echo "Verified runtime custom bridge network: $common_net"
}

tc1_6_internal_dns_service_discovery() {
  has_cmd docker || skip "docker not installed"
  local fe_cid
  fe_cid=$(compose ps -q "$FRONTEND_SERVICE" | head -n 1)
  assert_non_empty "$fe_cid" "Frontend container not running"

  local dns_out="" dns_err="" probe
  for probe in \
    "getent hosts '${BACKEND_SERVICE}'" \
    "nslookup '${BACKEND_SERVICE}'" \
    "node -e \"require('dns').lookup('${BACKEND_SERVICE}', (e,a)=>{if(e)process.exit(1);console.log(a);})\"" \
    "python3 -c \"import socket; print(socket.gethostbyname('${BACKEND_SERVICE}'))\""; do
    if dns_out=$(docker exec "$fe_cid" sh -c "$probe" 2>&1) \
        && [[ -n "$dns_out" ]] \
        && ! grep -qiE "can't find|can't resolve|nxdomain|servfail|timed out|not found|no such host" <<<"$dns_out"; then
      break
    fi
    dns_err="$dns_out"
    dns_out=""
  done
  assert_non_empty "$dns_out" "Frontend container failed to resolve backend hostname '${BACKEND_SERVICE}' via Docker DNS: ${dns_err:-no resolver available}"

  local conn_ok=false
  for probe in \
    "nc -z -w 3 '${BACKEND_SERVICE}' '${BACKEND_INTERNAL_PORT}'" \
    "curl -s -o /dev/null --max-time 3 'http://${BACKEND_SERVICE}:${BACKEND_INTERNAL_PORT}/'" \
    "wget -q -S -O /dev/null -T 3 'http://${BACKEND_SERVICE}:${BACKEND_INTERNAL_PORT}/' 2>&1 | grep -q 'HTTP/'" \
    "node -e \"const s=require('net').connect(${BACKEND_INTERNAL_PORT},'${BACKEND_SERVICE}',()=>process.exit(0));s.on('error',()=>process.exit(1));setTimeout(()=>process.exit(1),3000)\"" \
    "python3 -c \"import socket; s=socket.create_connection(('${BACKEND_SERVICE}', int('${BACKEND_INTERNAL_PORT}')), 3); s.close()\""; do
    if docker exec "$fe_cid" sh -c "$probe" >/dev/null 2>&1; then
      conn_ok=true
      break
    fi
  done
  [[ "$conn_ok" == true ]] || fail "Frontend cannot connect to ${BACKEND_SERVICE}:${BACKEND_INTERNAL_PORT} over bridge network"

  echo "Internal DNS resolved '${BACKEND_SERVICE}' and TCP:${BACKEND_INTERNAL_PORT} reachable"
}

tc1_7_runtime_backend_isolation_negative() {
  has_cmd docker || skip "docker not installed"
  local be_cid
  be_cid=$(compose ps -q "$BACKEND_SERVICE" | head -n 1)
  assert_non_empty "$be_cid" "Backend container not running"

  local mapped_ports
  mapped_ports=$(docker port "$be_cid" || true)
  [[ -z "$mapped_ports" ]] || fail "Backend container exposes host ports at runtime: $mapped_ports"
  assert_port_closed "127.0.0.1" "$BACKEND_INTERNAL_PORT"
  echo "Backend port ${BACKEND_INTERNAL_PORT} confirmed unreachable from host"
}

tc1_8_nginx_syntax_and_reverse_proxy_headers() {
  local nginx_dump="" container="$NGINX_CONTAINER"

  # Auto-detect any containerized Nginx (frontend container, dedicated proxy, or standalone)
  if [[ -z "$container" ]] && has_cmd docker; then
    local cid dump candidates=() picked=""
    while IFS= read -r cid; do
      [[ -z "$cid" ]] && continue
      docker exec "$cid" nginx -v >/dev/null 2>&1 || continue
      dump=$(docker exec "$cid" nginx -T 2>/dev/null | grep -vE '^[[:space:]]*#')
      if grep -Eq 'proxy_pass[[:space:]]+https?://' <<<"$dump" && \
         grep -Eq 'proxy_set_header[[:space:]]+Host[[:space:]]' <<<"$dump" && \
         grep -Eq 'proxy_set_header[[:space:]]+X-Real-IP[[:space:]]' <<<"$dump" && \
         grep -Eq 'proxy_set_header[[:space:]]+X-Forwarded-For[[:space:]]' <<<"$dump" && \
         grep -Eq 'proxy_set_header[[:space:]]+X-Forwarded-Proto[[:space:]]' <<<"$dump"; then
        picked="$cid"
        break
      fi
      candidates+=("$cid")
    done < <( { compose ps -q 2>/dev/null; docker ps -q 2>/dev/null; } )
    if [[ -z "$picked" && ${#candidates[@]} -gt 0 ]]; then
      picked="${candidates[0]}"
    fi
    container="$picked"
  fi

  if [[ -n "$container" ]]; then
    has_cmd docker || skip "docker not installed"
    docker exec "$container" nginx -t >/dev/null 2>&1 || fail "Nginx syntax test failed in container $container"
    nginx_dump=$(docker exec "$container" nginx -T 2>/dev/null)
  elif has_cmd nginx; then
    nginx -t >/dev/null 2>&1 || fail "Host nginx -t syntax check failed (run with sudo or use a containerized Nginx / set NGINX_CONTAINER)"
    nginx_dump=$(nginx -T 2>/dev/null)
  else
    skip "Neither NGINX_CONTAINER nor any containerized/host nginx available"
  fi

  # Ignore commented-out directives
  nginx_dump=$(grep -vE '^[[:space:]]*#' <<<"$nginx_dump")

  assert_regex "$nginx_dump" 'proxy_pass[[:space:]]+https?://' "Missing proxy_pass directive"
  assert_regex "$nginx_dump" 'proxy_set_header[[:space:]]+Host[[:space:]]+\$host' "Missing Host header forwarding"
  assert_regex "$nginx_dump" 'proxy_set_header[[:space:]]+X-Real-IP[[:space:]]+\$remote_addr' "Missing X-Real-IP header forwarding"
  assert_regex "$nginx_dump" 'proxy_set_header[[:space:]]+X-Forwarded-For[[:space:]]+\$proxy_add_x_forwarded_for' "Missing X-Forwarded-For header forwarding"
  assert_regex "$nginx_dump" 'proxy_set_header[[:space:]]+X-Forwarded-Proto[[:space:]]+\$scheme' "Missing X-Forwarded-Proto header forwarding"
  echo "Nginx syntax valid and all 4 reverse-proxy forwarding headers present"
}

tc1_9_nginx_live_http_forwarding() {
  has_cmd curl || skip "curl not installed"
  assert_http_status "$NGINX_URL" "200|301|302|304" 10

  local headers
  headers=$(curl -sSI --max-time 10 "$NGINX_URL")
  grep -iEq '^server:.*nginx' <<<"$headers" || fail "Response from $NGINX_URL missing Nginx Server header"

  local api_code
  api_code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 10 "${NGINX_URL%/}${NGINX_API_PATH}")
  [[ ! "$api_code" =~ ^(000|502|503|504)$ ]] || fail "Reverse proxy upstream failure on ${NGINX_API_PATH} (HTTP $api_code)"
  echo "Nginx live frontend (OK) and upstream proxy ${NGINX_API_PATH} (HTTP $api_code)"
}

# ==============================================================================
# SUITE 2: LAB 2 — CONTAINER REGISTRY (LOCALHOST OR CLOUD) & VM DEPLOYMENT
# ==============================================================================
tc2_1_image_semver_tagging() {
  [[ -n "$REGISTRY_FRONTEND_IMAGE" && -n "$REGISTRY_BACKEND_IMAGE" ]] || skip "REGISTRY_FRONTEND_IMAGE / REGISTRY_BACKEND_IMAGE not set"
  local img
  for img in "$REGISTRY_FRONTEND_IMAGE" "$REGISTRY_BACKEND_IMAGE"; do
    assert_regex "$img" '^[^/]+/([^:]+):v?[0-9]+\.[0-9]+(\.[0-9]+)?([a-zA-Z0-9._-]*)?$' \
      "Image '$img' must include registry/repo and an explicit semantic version tag (not :latest)"
  done
  echo "Verified versioned registry references"
}

tc2_2_remote_registry_manifest_pullable() {
  has_cmd docker && has_cmd jq && has_cmd curl || skip "docker, jq or curl not installed"
  [[ -n "$REGISTRY_FRONTEND_IMAGE" && -n "$REGISTRY_BACKEND_IMAGE" ]] || skip "Registry images not configured"

  local accept="application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json"
  local img manifest digest reg rest repo tag code
  for img in "$REGISTRY_FRONTEND_IMAGE" "$REGISTRY_BACKEND_IMAGE"; do
    if [[ "$img" == localhost:* || "$img" == 127.0.0.1:* ]]; then
      reg="${img%%/*}"
      rest="${img#*/}"
      repo="${rest%:*}"
      tag="${rest##*:}"
      # Without Accept headers the registry can return 404 for valid OCI images
      code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 10 -H "Accept: ${accept}" \
        "http://${reg}/v2/${repo}/manifests/${tag}") || true
      assert_eq "$code" "200" "Manifest for '$img' not found in registry"
    else
      manifest=$(docker manifest inspect "$img" 2>&1) || fail "Image '$img' not found in registry: $manifest"
      digest=$(jq -r '.config.digest // .manifests[0].digest // ""' <<<"$manifest")
      assert_non_empty "$digest" "No valid OCI digest found for $img"
    fi
  done
  echo "Both frontend and backend manifests verified live in registry"
}

tc2_3_vm_public_endpoint_and_latency() {
  [[ -n "$VM_PUBLIC_IP" ]] || skip "VM_PUBLIC_IP not configured"
  has_cmd curl || skip "curl not installed"

  local url="http://${VM_PUBLIC_IP}:${VM_WEB_PORT}"
  local metrics code total_time body_size
  metrics=$(curl -sS -o "${TMP_DIR}/vm_body.html" -w "%{http_code} %{time_total} %{size_download}" --max-time 15 "$url" 2>/dev/null) || true
  read -r code total_time body_size <<<"${metrics:-000 0 0}"

  [[ "$code" =~ ^(200|301|302|304)$ ]] || fail "VM endpoint $url returned HTTP $code"
  assert_ge "$body_size" 50 "VM response body suspiciously small (${body_size} bytes)"
  echo "VM $url healthy (HTTP $code, ${body_size}B, latency=${total_time}s)"
}

tc2_4_vm_firewall_negative_port_scan() {
  [[ -n "$VM_PUBLIC_IP" ]] || skip "VM_PUBLIC_IP not configured"
  # An unreachable VM would otherwise look like a perfect firewall
  port_open "$VM_PUBLIC_IP" "$VM_WEB_PORT" || fail "VM ${VM_PUBLIC_IP}:${VM_WEB_PORT} unreachable; cannot verify firewall"
  local ports p
  IFS=',' read -ra ports <<<"$VM_RESTRICTED_PORTS"
  for p in "${ports[@]}"; do
    [[ -z "$p" ]] && continue
    assert_port_closed "$VM_PUBLIC_IP" "$p"
  done
  echo "Verified restricted ports (${VM_RESTRICTED_PORTS}) are blocked by VM firewall"
}

tc2_5_vm_ssh_runtime_audit() {
  [[ -n "$VM_PUBLIC_IP" && -n "$VM_SSH_USER" && -n "$VM_SSH_KEY" ]] || skip "SSH credentials (VM_SSH_USER/VM_SSH_KEY) not provided"
  has_cmd ssh || skip "ssh client not installed"

  local remote_ps
  remote_ps=$(ssh -i "$VM_SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
    "${VM_SSH_USER}@${VM_PUBLIC_IP}" "docker ps --format '{{.Image}} {{.Status}}'" 2>&1) \
    || fail "SSH audit failed: $remote_ps"

  # Strip the tag, then the registry host (it may differ as seen from the VM)
  local repo="${REGISTRY_FRONTEND_IMAGE%:*}"
  repo="${repo#*/}"
  local match
  match=$(grep -F -- "${repo}:" <<<"$remote_ps" || true)
  assert_non_empty "$match" "Published frontend image '$repo' not running on VM"
  assert_contains "$match" " Up " "Frontend container on VM is not up"
  echo "VM confirmed running published registry containers"
}

# ==============================================================================
# SUITE 3: LAB 3 — TERRAFORM INFRASTRUCTURE AS CODE
# ==============================================================================
tc3_1_terraform_files_and_fmt() {
  has_cmd terraform || skip "terraform not installed"
  [[ -d "$TF_DIR" ]] || fail "Terraform directory not found: $TF_DIR"
  local tf_count
  tf_count=$(find "$TF_DIR" -maxdepth 2 -name "*.tf" -not -path "*/.terraform/*" | wc -l | tr -d ' ')
  assert_ge "$tf_count" 1 "No .tf configuration files found in $TF_DIR"

  terraform -chdir="$TF_DIR" fmt -check -recursive >/dev/null 2>&1 || fail "Terraform formatting check failed (run 'terraform fmt -recursive')"
  echo "Found $tf_count .tf files; HCL formatting valid"
}

tc3_2_terraform_secret_leak_scanner() {
  [[ -d "$TF_DIR" ]] || fail "Terraform directory not found: $TF_DIR"
  local leaks
  leaks=$(grep -rnE '(AKIA[0-9A-Z]{16}|aws_secret_access_key[[:space:]]*=|BEGIN (RSA|OPENSSH|EC) PRIVATE KEY|client_secret[[:space:]]*=[[:space:]]*"[^$])' \
    "$TF_DIR" --include="*.tf" --include="*.tfvars" --exclude-dir=".terraform" 2>/dev/null | cut -d: -f1,2 || true)
  [[ -z "$leaks" ]] || fail "Hardcoded credentials/secrets detected at: $leaks"

  if [[ -f "${TF_DIR%/}/.gitignore" || -f ".gitignore" ]]; then
    local gi
    gi=$(cat "${TF_DIR%/}/.gitignore" .gitignore 2>/dev/null || true)
    assert_regex "$gi" '(\.tfstate|\.terraform)' ".gitignore should exclude .terraform/ and *.tfstate files"
  elif [[ "$STRICT_MODE" == true ]]; then
    fail "Strict mode: missing .gitignore protecting Terraform state files"
  fi
  echo "Zero hardcoded secrets detected in Terraform configs"
}

tc3_3_terraform_validate_json() {
  has_cmd terraform && has_cmd jq || skip "terraform or jq not installed"
  [[ -d "$TF_DIR" ]] || fail "Terraform directory not found: $TF_DIR"

  terraform -chdir="$TF_DIR" init -backend=false -input=false >/dev/null 2>&1 \
    || fail "terraform init -backend=false failed"
  local val_json valid
  val_json=$(terraform -chdir="$TF_DIR" validate -json 2>/dev/null) || true
  valid=$(jq -r '.valid // false' <<<"$val_json" 2>/dev/null || echo "false")
  assert_eq "$valid" "true" "terraform validate failed: $val_json"
  echo "terraform validate passed (0 errors)"
}

tc3_4_terraform_hcl_resource_coverage() {
  [[ -d "$TF_DIR" ]] || fail "Terraform directory not found: $TF_DIR"
  local all_hcl
  all_hcl=$(find "$TF_DIR" -type f -name "*.tf" -not -path "*/.terraform/*" -exec cat {} + 2>/dev/null \
    | grep -vE '^[[:space:]]*(#|//)' || true)

  assert_regex "$all_hcl" 'provider[[:space:]]+"(docker|virtualbox|libvirt|aws|google|azurerm|digitalocean|oci)"' \
    "Missing provider block (docker/virtualbox/libvirt or cloud)"
  assert_regex "$all_hcl" 'resource[[:space:]]+"(docker_container|virtualbox_vm|libvirt_domain|aws_instance|google_compute_instance|azurerm_linux_virtual_machine|digitalocean_droplet|oci_core_instance)"' \
    "Missing compute/container resource block"
  assert_regex "$all_hcl" 'resource[[:space:]]+"(docker_network|libvirt_network|aws_security_group|google_compute_firewall|azurerm_network_security_group|digitalocean_firewall|oci_core_security_list)"' \
    "Missing network/firewall resource block"
  assert_regex "$all_hcl" '(tags|labels)[[:space:]]*(=|\{)' "Missing resource tags or labels"
  assert_regex "$all_hcl" 'output[[:space:]]+"[^"]*([Ii][Pp]|[Uu][Rr][Ll]|[Ee][Nn][Dd][Pp][Oo][Ii][Nn][Tt]|[Pp][Oo][Rr][Tt])[^"]*"' "Missing output block exposing endpoint/IP"
  echo "HCL covers provider, compute/container, network/firewall, tags/labels, and output"
}

tc3_5_terraform_idempotency_and_drift_check() {
  has_cmd terraform || skip "terraform not installed"
  [[ -d "$TF_DIR" ]] || fail "Terraform directory not found: $TF_DIR"
  [[ "$TF_EXPECT_DESTROYED" == true ]] && skip "TF_EXPECT_DESTROYED=true; skipping live drift check"

  terraform -chdir="$TF_DIR" init -input=false >/dev/null 2>&1 || fail "terraform init failed"
  local rc=0
  terraform -chdir="$TF_DIR" plan -detailed-exitcode -input=false -no-color >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" "0" "Terraform plan is not idempotent or errored (exit_code=$rc; expected 0 = zero drift)"
  echo "Terraform plan returned exit code 0 (strictly idempotent, zero drift)"
}

tc3_6_terraform_state_or_teardown_evidence() {
  has_cmd terraform && has_cmd jq || skip "terraform or jq not installed"
  [[ -d "$TF_DIR" ]] || fail "Terraform directory not found: $TF_DIR"

  local state_cnt
  state_cnt=$(terraform -chdir="$TF_DIR" state list 2>/dev/null | grep -c . || true)

  if [[ "$TF_EXPECT_DESTROYED" == true ]]; then
    assert_eq "$state_cnt" "0" "Post-teardown mode expects 0 resources in state, found $state_cnt"
    [[ -f "$TF_DESTROY_LOG" ]] || fail "Expected destroy evidence log at $TF_DESTROY_LOG"
    local log_text
    log_text=$(sed $'s/\x1b\\[[0-9;]*m//g' "$TF_DESTROY_LOG")
    assert_regex "$log_text" 'Destroy complete! Resources: [1-9][0-9]* destroyed' "Destroy log does not show resources destroyed"
    echo "Verified clean teardown (0 state resources + destroy log confirmed)"
  else
    local out_json
    assert_ge "$state_cnt" 2 "Expected >=2 provisioned resources in Terraform state"
    out_json=$(terraform -chdir="$TF_DIR" output -json 2>/dev/null || echo "{}")
    assert_regex "$out_json" '(localhost|[0-9]{1,3}(\.[0-9]{1,3}){3})' "Terraform outputs do not contain a valid IP/localhost endpoint"
    echo "State tracks $state_cnt live resources with valid endpoint output"
  fi
}

# ==============================================================================
# SUITE 4: LAB 4 — KUBERNETES DEPLOYMENT, SERVICE & SELF-HEALING CHAOS
# ==============================================================================
k8s_selector() {
  kubectl get deployment "$K8S_DEPLOYMENT_NAME" -n "$K8S_NAMESPACE" -o json \
    | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")'
}

tc4_1_k8s_manifest_structural_audit() {
  [[ -d "$K8S_MANIFEST_DIR" ]] || fail "Kubernetes manifest directory not found: $K8S_MANIFEST_DIR"
  local all_yaml
  all_yaml=$(cat "$K8S_MANIFEST_DIR"/*.y*ml 2>/dev/null || true)
  assert_non_empty "$all_yaml" "No YAML manifests found in $K8S_MANIFEST_DIR"

  assert_regex "$all_yaml" 'apiVersion:[[:space:]]*apps/v1' "Missing Deployment apiVersion: apps/v1"
  assert_regex "$all_yaml" 'kind:[[:space:]]*Deployment' "Missing Deployment kind"
  assert_regex "$all_yaml" 'kind:[[:space:]]*Service' "Missing Service kind"
  assert_regex "$all_yaml" 'matchLabels:' "Missing Deployment selector.matchLabels"
  assert_regex "$all_yaml" 'containerPort:' "Missing containerPort in Pod template"
  assert_regex "$all_yaml" 'targetPort:' "Missing targetPort in Service spec"
  assert_regex "$all_yaml" 'type:[[:space:]]*(NodePort|LoadBalancer|ClusterIP)' "Missing explicit Service type"
  echo "Static Kubernetes manifest structure verified"
}

tc4_2_k8s_server_dry_run() {
  has_cmd kubectl || skip "kubectl not installed"
  [[ -d "$K8S_MANIFEST_DIR" ]] || fail "Manifest directory missing"
  local out
  out=$(kubectl apply --dry-run=server -n "$K8S_NAMESPACE" -f "$K8S_MANIFEST_DIR" 2>&1) \
    || fail "kubectl server-side dry-run failed: $out"
  echo "Server-side dry-run passed against active API server"
}

tc4_3_k8s_deployment_replicas_and_rollout() {
  has_cmd kubectl && has_cmd jq || skip "kubectl or jq not installed"
  local dep_json
  dep_json=$(kubectl get deployment "$K8S_DEPLOYMENT_NAME" -n "$K8S_NAMESPACE" -o json 2>/dev/null) \
    || fail "Deployment '$K8S_DEPLOYMENT_NAME' not found in namespace '$K8S_NAMESPACE'"

  local spec_rep ready_rep unavail_rep
  spec_rep=$(jq -r '.spec.replicas // 0' <<<"$dep_json")
  ready_rep=$(jq -r '.status.readyReplicas // 0' <<<"$dep_json")
  unavail_rep=$(jq -r '.status.unavailableReplicas // 0' <<<"$dep_json")

  assert_ge "$spec_rep" "$K8S_MIN_REPLICAS" "Deployment spec.replicas below required minimum ($K8S_MIN_REPLICAS)"
  assert_eq "$ready_rep" "$spec_rep" "Not all replicas are ready ($ready_rep/$spec_rep)"
  assert_eq "$unavail_rep" "0" "Deployment reports unavailable replicas ($unavail_rep)"
  echo "Deployment '$K8S_DEPLOYMENT_NAME' healthy ($ready_rep/$spec_rep ready)"
}

tc4_4_k8s_pods_health_and_selector_match() {
  has_cmd kubectl && has_cmd jq || skip "kubectl or jq not installed"
  local selector pods_json count bad_pods
  selector=$(k8s_selector)
  assert_non_empty "$selector" "Could not extract selector from Deployment"

  # Pods being terminated are not counted
  pods_json=$(kubectl get pods -n "$K8S_NAMESPACE" -l "$selector" -o json \
    | jq '.items |= map(select(.metadata.deletionTimestamp == null))')
  count=$(jq '.items | length' <<<"$pods_json")
  assert_ge "$count" "$K8S_MIN_REPLICAS" "Fewer than $K8S_MIN_REPLICAS Pods match selector '$selector'"

  bad_pods=$(jq -r '.items[] | select(.status.phase != "Running" or ((.status.containerStatuses // []) | length == 0 or any(.[]; .ready != true))) | .metadata.name' <<<"$pods_json")
  [[ -z "$bad_pods" ]] || fail "Unhealthy/unready Pods detected: $bad_pods"
  echo "All $count Pods matching '$selector' are Running & Ready"
}

tc4_5_k8s_service_and_endpoints_alignment() {
  has_cmd kubectl && has_cmd jq || skip "kubectl or jq not installed"
  local svc_json svc_type ep_ips
  svc_json=$(kubectl get service "$K8S_SERVICE_NAME" -n "$K8S_NAMESPACE" -o json 2>/dev/null) \
    || fail "Service '$K8S_SERVICE_NAME' not found"

  svc_type=$(jq -r '.spec.type' <<<"$svc_json")
  [[ "$svc_type" =~ ^(NodePort|LoadBalancer)$ ]] || fail "Frontend Service '$K8S_SERVICE_NAME' must be NodePort or LoadBalancer (got $svc_type)"

  ep_ips=$(kubectl get endpoints "$K8S_SERVICE_NAME" -n "$K8S_NAMESPACE" -o json 2>/dev/null \
    | jq '[.subsets[]?.addresses[]?.ip] | length')
  assert_ge "$ep_ips" "$K8S_MIN_REPLICAS" "Service '$K8S_SERVICE_NAME' has only $ep_ips ready Endpoint IPs (expected >= $K8S_MIN_REPLICAS)"

  if kubectl get service "$K8S_BACKEND_SERVICE_NAME" -n "$K8S_NAMESPACE" >/dev/null 2>&1; then
    local be_type
    be_type=$(kubectl get service "$K8S_BACKEND_SERVICE_NAME" -n "$K8S_NAMESPACE" -o jsonpath='{.spec.type}')
    assert_eq "$be_type" "ClusterIP" "Backend Service '$K8S_BACKEND_SERVICE_NAME' should be internal ClusterIP"
  fi
  echo "Service '$K8S_SERVICE_NAME' ($svc_type) routing to $ep_ips ready Pod endpoints"
}

tc4_6_k8s_chaos_pod_self_healing() {
  [[ "$ALLOW_DESTRUCTIVE" == true ]] || skip "Pass --allow-destructive to execute live Pod deletion chaos test"
  has_cmd kubectl && has_cmd jq || skip "kubectl or jq not installed"

  local selector victim_pod victim_uid
  selector=$(k8s_selector)
  assert_non_empty "$selector" "Could not extract selector from Deployment"

  victim_pod=$(kubectl get pods -n "$K8S_NAMESPACE" -l "$selector" -o jsonpath='{.items[0].metadata.name}')
  assert_non_empty "$victim_pod" "No Pod available to terminate"
  victim_uid=$(kubectl get pod "$victim_pod" -n "$K8S_NAMESPACE" -o jsonpath='{.metadata.uid}')

  kubectl delete pod "$victim_pod" -n "$K8S_NAMESPACE" --wait=false >/dev/null 2>&1 \
    || fail "Could not delete Pod $victim_pod"

  local start=$SECONDS ready_rep still_exists
  while (( SECONDS - start < 60 )); do
    ready_rep=$(kubectl get deployment "$K8S_DEPLOYMENT_NAME" -n "$K8S_NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    still_exists=$(kubectl get pods -n "$K8S_NAMESPACE" -l "$selector" -o json \
      | jq -r --arg u "$victim_uid" '[.items[] | select(.metadata.uid == $u)] | length')
    if (( ${ready_rep:-0} >= K8S_MIN_REPLICAS )) && [[ "$still_exists" == "0" ]]; then
      echo "Self-healing verified: terminated $victim_pod (UID=$victim_uid), recovered $ready_rep ready replicas in $((SECONDS - start))s"
      return 0
    fi
    sleep 2
  done
  fail "Self-healing timeout: Deployment failed to recover $K8S_MIN_REPLICAS ready replicas after deleting $victim_pod"
}

tc4_7_k8s_service_http_traffic() {
  has_cmd kubectl && has_cmd curl || skip "kubectl or curl not installed"
  if [[ -n "$K8S_SERVICE_URL" ]]; then
    assert_http_status "$K8S_SERVICE_URL" "200|301|302|304" 10
    echo "Service external URL $K8S_SERVICE_URL reachable"
  else
    local svc_port local_port=18888
    svc_port=$(kubectl get service "$K8S_SERVICE_NAME" -n "$K8S_NAMESPACE" -o jsonpath='{.spec.ports[0].port}')
    assert_non_empty "$svc_port" "Could not read port of Service '$K8S_SERVICE_NAME'"
    kubectl port-forward -n "$K8S_NAMESPACE" "svc/${K8S_SERVICE_NAME}" "${local_port}:${svc_port}" >/dev/null 2>&1 &
    PF_PID=$!
    # Runs even when an assertion below exits early
    trap 'kill "$PF_PID" 2>/dev/null' EXIT
    local i
    for i in {1..20}; do
      port_open 127.0.0.1 "$local_port" && break
      sleep 0.5
    done
    kill -0 "$PF_PID" 2>/dev/null || fail "kubectl port-forward exited (is port $local_port already in use?)"
    assert_http_status "http://127.0.0.1:${local_port}" "200|301|302|304" 10
    echo "Service '$K8S_SERVICE_NAME' verified live over port-forward (port $svc_port)"
  fi
}

# ==============================================================================
# SUITE 5: LAB 5 — HELM CHART PACKAGING & FULL LIFECYCLE PIPELINE
# ==============================================================================
tc5_1_helm_chart_structure_and_strict_lint() {
  has_cmd helm || skip "helm not installed"
  [[ -d "$HELM_CHART_DIR" ]] || fail "Helm chart directory not found: $HELM_CHART_DIR"
  [[ -f "${HELM_CHART_DIR}/Chart.yaml" ]] || fail "Missing Chart.yaml"
  [[ -f "${HELM_CHART_DIR}/values.yaml" ]] || fail "Missing values.yaml"
  [[ -d "${HELM_CHART_DIR}/templates" ]] || fail "Missing templates/ directory"

  local lint_out
  lint_out=$(helm lint --strict "$HELM_CHART_DIR" 2>&1) || fail "helm lint --strict failed: $lint_out"
  echo "Helm chart structure valid and passed 'helm lint --strict'"
}

tc5_2_helm_parameterization_anti_hardcoding() {
  has_cmd helm || skip "helm not installed"
  [[ -d "$HELM_CHART_DIR" ]] || fail "Helm chart directory not found"

  local sentinel_tag="verify-tag-999" sentinel_rep="7" sentinel_port="18443"
  local rendered
  rendered=$(helm template ssed-test "$HELM_CHART_DIR" \
    --set "${HELM_IMAGE_TAG_KEY}=${sentinel_tag}" \
    --set "${HELM_REPLICAS_KEY}=${sentinel_rep}" \
    --set "${HELM_PORT_KEY}=${sentinel_port}" 2>&1) || fail "helm template rendering failed: $rendered"

  assert_contains "$rendered" "$sentinel_tag" "Chart image tag appears hardcoded; ignored --set ${HELM_IMAGE_TAG_KEY}"
  assert_regex "$rendered" "replicas:[[:space:]]*${sentinel_rep}" "Chart replicas appear hardcoded; ignored --set ${HELM_REPLICAS_KEY}"
  assert_regex "$rendered" "port:[[:space:]]*${sentinel_port}" "Chart service port appears hardcoded; ignored --set ${HELM_PORT_KEY}"
  echo "Dynamic Go templating verified for tag, replicas, and service port"
}

tc5_3_helm_sandbox_install_rev1() {
  [[ "$ALLOW_DESTRUCTIVE" == true ]] || skip "Pass --allow-destructive to execute full live Helm sandbox lifecycle"
  has_cmd helm && has_cmd kubectl && has_cmd jq || skip "helm, kubectl, or jq missing"

  local ns="ssed-helm-${RUN_ID##*-}-$$"
  kubectl create namespace "$ns" >/dev/null 2>&1 || fail "Could not create sandbox namespace $ns"
  echo "$ns" > "${TMP_DIR}/helm_sandbox_ns"

  local out
  out=$(helm install "$HELM_RELEASE_NAME" "$HELM_CHART_DIR" -n "$ns" \
    --set "${HELM_IMAGE_TAG_KEY}=${HELM_V1_TAG}" --wait --timeout 60s 2>&1) \
    || fail "Helm install (v1=${HELM_V1_TAG}) failed in sandbox namespace $ns: $out"

  local rev status
  rev=$(helm history "$HELM_RELEASE_NAME" -n "$ns" -o json | jq -r '.[-1].revision')
  status=$(helm history "$HELM_RELEASE_NAME" -n "$ns" -o json | jq -r '.[-1].status')
  assert_eq "$rev" "1" "Initial install must be Revision 1"
  assert_eq "$status" "deployed" "Release status must be deployed"
  echo "Sandbox install succeeded (ns=$ns, Revision 1, tag=$HELM_V1_TAG)"
}

tc5_4_helm_sandbox_upgrade_rev2() {
  [[ -f "${TMP_DIR}/helm_sandbox_ns" ]] || skip "Depends on TC5.3 sandbox install"
  local ns; ns=$(cat "${TMP_DIR}/helm_sandbox_ns")

  local out
  out=$(helm upgrade "$HELM_RELEASE_NAME" "$HELM_CHART_DIR" -n "$ns" \
    --set "${HELM_IMAGE_TAG_KEY}=${HELM_V2_TAG}" --atomic --wait --timeout 60s 2>&1) \
    || fail "Helm upgrade (v2=${HELM_V2_TAG}) failed: $out"

  local rev live_images
  rev=$(helm history "$HELM_RELEASE_NAME" -n "$ns" -o json | jq -r '.[-1].revision')
  assert_eq "$rev" "2" "Upgrade must increment release to Revision 2"

  live_images=$(kubectl get deployments -n "$ns" -o jsonpath='{.items[*].spec.template.spec.containers[*].image}')
  assert_contains "$live_images" ":$HELM_V2_TAG" "Live Deployment image was not updated to $HELM_V2_TAG"
  echo "Sandbox upgrade succeeded (Revision 2, live image contains $HELM_V2_TAG)"
}

tc5_5_helm_sandbox_rollback_rev3() {
  [[ -f "${TMP_DIR}/helm_sandbox_ns" ]] || skip "Depends on TC5.3/TC5.4 sandbox"
  local ns; ns=$(cat "${TMP_DIR}/helm_sandbox_ns")

  helm rollback "$HELM_RELEASE_NAME" 1 -n "$ns" --wait --timeout 60s >/dev/null 2>&1 \
    || fail "Helm rollback to Revision 1 failed"

  local hist rev desc live_images
  hist=$(helm history "$HELM_RELEASE_NAME" -n "$ns" -o json)
  rev=$(jq -r '.[-1].revision' <<<"$hist")
  desc=$(jq -r '.[-1].description' <<<"$hist")
  assert_eq "$rev" "3" "Rollback must create a new monotonic Revision 3 (not overwrite Revision 1)"
  assert_regex "$desc" '[Rr]ollback to 1' "Release history description missing rollback audit note"

  live_images=$(kubectl get deployments -n "$ns" -o jsonpath='{.items[*].spec.template.spec.containers[*].image}')
  assert_contains "$live_images" ":$HELM_V1_TAG" "Live Deployment did not revert to v1 tag ($HELM_V1_TAG)"
  echo "Sandbox rollback succeeded (Revision 3 recorded; live image reverted to $HELM_V1_TAG)"
}

tc5_6_helm_sandbox_uninstall_and_orphan_check() {
  [[ -f "${TMP_DIR}/helm_sandbox_ns" ]] || skip "Depends on TC5.3 sandbox"
  local ns; ns=$(cat "${TMP_DIR}/helm_sandbox_ns")

  helm uninstall "$HELM_RELEASE_NAME" -n "$ns" --wait >/dev/null 2>&1 || fail "Helm uninstall failed"

  local rel_cnt dep_cnt svc_cnt
  rel_cnt=$(helm list -n "$ns" -o json | jq 'length')
  dep_cnt=$(kubectl get deployments -n "$ns" -o json | jq '.items | length')
  svc_cnt=$(kubectl get services -n "$ns" -o json | jq '.items | length')

  assert_eq "$rel_cnt" "0" "Release still present after uninstall"
  assert_eq "$dep_cnt" "0" "Orphaned Deployments left behind after helm uninstall ($dep_cnt)"
  assert_eq "$svc_cnt" "0" "Orphaned Services left behind after helm uninstall ($svc_cnt)"
  echo "Sandbox uninstall cleanly purged release and all Kubernetes resources (0 orphans)"
}

# ==============================================================================
# SUITE 6: LAB 6 — PROMETHEUS METRICS/ALERTS & GRAFANA DASHBOARDS
# ==============================================================================
grafana_curl() {
  local path="$1"
  if [[ -n "$GRAFANA_API_TOKEN" ]]; then
    curl -sS --max-time 10 -H "Authorization: Bearer ${GRAFANA_API_TOKEN}" "${GRAFANA_URL%/}${path}"
  else
    curl -sS --max-time 10 -u "${GRAFANA_USER}:${GRAFANA_PASS}" "${GRAFANA_URL%/}${path}"
  fi
}

tc6_1_prometheus_health_and_targets() {
  has_cmd curl && has_cmd jq || skip "curl or jq not installed"
  assert_http_status "${PROMETHEUS_URL%/}/-/healthy" "200" 10
  assert_http_status "${PROMETHEUS_URL%/}/-/ready" "200" 10

  local targets_json up_count jobs
  targets_json=$(curl -sS --max-time 10 "${PROMETHEUS_URL%/}/api/v1/targets")
  assert_eq "$(jq -r '.status' <<<"$targets_json")" "success" "Prometheus /api/v1/targets API error"

  up_count=$(jq '[.data.activeTargets[] | select(.health == "up")] | length' <<<"$targets_json")
  assert_ge "$up_count" 2 "Expected at least 2 UP scrape targets (e.g., host/container exporter + app), found $up_count"
  jobs=$(jq -r '[.data.activeTargets[] | select(.health == "up") | .labels.job] | unique | join(", ")' <<<"$targets_json")
  echo "Prometheus healthy with $up_count UP targets (jobs: $jobs)"
}

tc6_2_prometheus_promql_metrics_coverage() {
  has_cmd curl && has_cmd jq || skip "curl or jq not installed"
  local res cnt
  res=$(curl -sS --max-time 10 --data-urlencode 'query=up == 1' "${PROMETHEUS_URL%/}/api/v1/query")
  cnt=$(jq '.data.result | length' <<<"$res")
  assert_ge "$cnt" 1 "PromQL 'up == 1' returned no active series"

  res=$(curl -sS --max-time 10 --data-urlencode 'query={__name__=~".*(http_request|request_duration|response_time|probe_duration|process_cpu|container_cpu|node_cpu).*"}' "${PROMETHEUS_URL%/}/api/v1/query")
  cnt=$(jq '.data.result | length' <<<"$res")
  assert_ge "$cnt" 1 "No application HTTP latency/throughput or host CPU metrics found in TSDB"
  echo "Verified live PromQL time-series vectors ($cnt matching telemetry series)"
}

tc6_3_prometheus_alert_rules_audit() {
  has_cmd curl && has_cmd jq || skip "curl or jq not installed"
  if [[ -f "$PROM_RULES_FILE" ]] && has_cmd promtool; then
    promtool check rules "$PROM_RULES_FILE" >/dev/null 2>&1 || fail "promtool rule validation failed on $PROM_RULES_FILE"
  fi

  local rules_json alert_count rule_text latency_rule avail_rule
  rules_json=$(curl -sS --max-time 10 "${PROMETHEUS_URL%/}/api/v1/rules?type=alert")
  alert_count=$(jq '[.data.groups[].rules[] | select(.type == "alerting")] | length' <<<"$rules_json")
  assert_ge "$alert_count" 2 "Expected at least 2 Prometheus alerting rules (latency + downtime/error), found $alert_count"

  # One line per rule, even when the PromQL is multi-line
  rule_text=$(jq -r '.data.groups[].rules[] | select(.type=="alerting") | (.name + " " + .query) | gsub("\n"; " ")' <<<"$rules_json")
  latency_rule=$(grep -iE '(latency|slow|duration|response_time|quantile)' <<<"$rule_text" || true)
  avail_rule=$(grep -iE '(down|up(\{[^}]*\})?[[:space:]]*==[[:space:]]*0|error|5xx|5\.\.|status_code)' <<<"$rule_text" || true)

  assert_non_empty "$latency_rule" "No alerting rule found covering slow response times / elevated latency"
  assert_non_empty "$avail_rule" "No alerting rule found covering service downtime or HTTP errors"

  if [[ "$REQUIRE_FIRING_ALERT" == true ]]; then
    local firing
    firing=$(curl -sS --max-time 10 "${PROMETHEUS_URL%/}/api/v1/alerts" \
      | jq '[.data.alerts[] | select(.state == "firing" or .state == "pending")] | length')
    assert_ge "$firing" 1 "Expected at least 1 pending/firing alert during incident verification"
  fi
  echo "Verified $alert_count alerting rules covering both latency and downtime/errors"
}

tc6_4_grafana_health_and_prometheus_datasource() {
  has_cmd curl && has_cmd jq || skip "curl or jq not installed"
  local health db_state ds_json prom_uid
  health=$(curl -sS --max-time 10 "${GRAFANA_URL%/}/api/health")
  db_state=$(jq -r '.database // ""' <<<"$health")
  assert_eq "$db_state" "ok" "Grafana /api/health database not ok: $health"

  ds_json=$(grafana_curl "/api/datasources")
  prom_uid=$(jq -r '.[] | select(.type == "prometheus") | .uid' <<<"$ds_json" 2>/dev/null | head -n 1)
  assert_non_empty "$prom_uid" "No Prometheus datasource found in Grafana (check credentials): $ds_json"

  local ds_health
  ds_health=$(grafana_curl "/api/datasources/uid/${prom_uid}/health" || echo "{}")
  if jq -e '.status' >/dev/null 2>&1 <<<"$ds_health"; then
    assert_eq "$(jq -r '.status' <<<"$ds_health")" "OK" "Grafana Prometheus datasource health check failed: $ds_health"
  fi
  echo "Grafana healthy and connected to Prometheus datasource (uid=$prom_uid)"
}

tc6_5_grafana_dashboard_panels_audit() {
  has_cmd curl && has_cmd jq || skip "curl or jq not installed"
  local search_json dash_uids best_panels=0 best_title="" valid_promql=0

  search_json=$(grafana_curl "/api/search?type=dash-db")
  dash_uids=$(jq -r '.[].uid' <<<"$search_json" 2>/dev/null || true)
  assert_non_empty "$dash_uids" "No custom Grafana dashboards found"

  local uid dash_json panels expr_cnt title
  while IFS= read -r uid; do
    [[ -z "$uid" ]] && continue
    dash_json=$(grafana_curl "/api/dashboards/uid/${uid}")
    title=$(jq -r '.dashboard.title // "untitled"' <<<"$dash_json")
    panels=$(jq '[.dashboard.panels[]?, .dashboard.panels[]?.panels[]?] | map(select(.type != "row")) | length' <<<"$dash_json")
    expr_cnt=$(jq '[.. | objects | .expr? | select(type == "string" and length > 0)] | length' <<<"$dash_json")
    # Prefer more panels; break ties by number of queries
    if (( panels > best_panels || (panels == best_panels && expr_cnt > valid_promql) )); then
      best_panels="$panels"
      best_title="$title"
      valid_promql="$expr_cnt"
    fi
  done <<<"$dash_uids"

  assert_ge "$best_panels" 4 "Dashboard '$best_title' has only $best_panels panels (expected >= 4: throughput, latency, error rate, CPU/mem)"
  assert_ge "$valid_promql" 4 "Dashboard '$best_title' has only $valid_promql non-empty PromQL queries (panels must not be empty placeholders)"
  echo "Verified Grafana dashboard '$best_title' ($best_panels panels, $valid_promql active PromQL expressions)"
}

# ==============================================================================
# 4. SUITE DISPATCHERS
# ==============================================================================
run_suite_lab1() {
  log_suite "SUITE 1: Lab 1 — Docker Compose, Bridge Network & Nginx Reverse Proxy"
  run_tc "TC1.1" "lab1" 2 "Dockerfiles exist for frontend/backend & pass syntax audit"     tc1_1_dockerfiles_audit
  run_tc "TC1.2" "lab1" 3 "Compose AST: shared user-defined bridge, depends_on & restart"  tc1_2_compose_syntax_and_network_ast
  run_tc "TC1.3" "lab1" 2 "Compose AST: backend publishes zero external host ports"        tc1_3_compose_backend_port_isolation_static
  run_tc "TC1.4" "lab1" 2 "Runtime: frontend & backend containers running with 0 restarts" tc1_4_containers_running_and_stable
  run_tc "TC1.5" "lab1" 2 "Runtime: containers share non-default custom bridge network"    tc1_5_runtime_custom_bridge_inspection
  run_tc "TC1.6" "lab1" 2 "Runtime: internal DNS resolves backend service & TCP connects"  tc1_6_internal_dns_service_discovery
  run_tc "TC1.7" "lab1" 1 "Security: backend port unreachable from host network"           tc1_7_runtime_backend_isolation_negative
  run_tc "TC1.8" "lab1" 2 "Nginx syntax valid & forwarding headers configured"             tc1_8_nginx_syntax_and_reverse_proxy_headers
  run_tc "TC1.9" "lab1" 2 "Nginx live HTTP proxy serves frontend & forwards API upstream"  tc1_9_nginx_live_http_forwarding
}

run_suite_lab2() {
  log_suite "SUITE 2: Lab 2 — Container Registry & Local VM Deployment"
  run_tc "TC2.1" "lab2" 2 "Image references follow registry + SemVer tagging convention"   tc2_1_image_semver_tagging
  run_tc "TC2.2" "lab2" 3 "OCI manifests pullable from container registry"                 tc2_2_remote_registry_manifest_pullable
  run_tc "TC2.3" "lab2" 3 "VM endpoint returns healthy HTTP response"                      tc2_3_vm_public_endpoint_and_latency
  run_tc "TC2.4" "lab2" 2 "VM firewall blocks restricted backend/database ports"           tc2_4_vm_firewall_negative_port_scan
  run_tc "TC2.5" "lab2" 2 "VM SSH audit confirms published registry containers"            tc2_5_vm_ssh_runtime_audit
}

run_suite_lab3() {
  log_suite "SUITE 3: Lab 3 — Terraform Declarative IaC Provisioning"
  run_tc "TC3.1" "lab3" 2 "Terraform files present & pass strict HCL formatting check"     tc3_1_terraform_files_and_fmt
  run_tc "TC3.2" "lab3" 2 "Zero hardcoded secrets/keys & state excluded via .gitignore"    tc3_2_terraform_secret_leak_scanner
  run_tc "TC3.3" "lab3" 3 "Terraform init & validate pass with 0 errors"                   tc3_3_terraform_validate_json
  run_tc "TC3.4" "lab3" 3 "HCL defines provider, compute/container, network, tags & out"   tc3_4_terraform_hcl_resource_coverage
  run_tc "TC3.5" "lab3" 3 "Idempotency check: terraform plan returns exit code 0"          tc3_5_terraform_idempotency_and_drift_check
  run_tc "TC3.6" "lab3" 2 "State tracks live resources (or verified clean destroy log)"    tc3_6_terraform_state_or_teardown_evidence
}

run_suite_lab4() {
  log_suite "SUITE 4: Lab 4 — Kubernetes Deployment, Service & Chaos Self-Healing"
  run_tc "TC4.1" "lab4" 2 "K8s YAML manifests contain Deployment, Service & core fields"   tc4_1_k8s_manifest_structural_audit
  run_tc "TC4.2" "lab4" 2 "Server-side dry-run passes against Kubernetes API server"       tc4_2_k8s_server_dry_run
  run_tc "TC4.3" "lab4" 3 "Deployment meets min replicas with 0 unavailable Pods"          tc4_3_k8s_deployment_replicas_and_rollout
  run_tc "TC4.4" "lab4" 3 "All selector-matched Pods are Running and Ready"                tc4_4_k8s_pods_health_and_selector_match
  run_tc "TC4.5" "lab4" 3 "Service exposes Pods via valid type & ready Endpoint IPs"       tc4_5_k8s_service_and_endpoints_alignment
  run_tc "TC4.6" "lab4" 4 "Chaos test: Pod deletion triggers self-healing with new UID"    tc4_6_k8s_chaos_pod_self_healing
  run_tc "TC4.7" "lab4" 3 "Live HTTP traffic succeeds through Kubernetes Service"          tc4_7_k8s_service_http_traffic
}

run_suite_lab5() {
  log_suite "SUITE 5: Lab 5 — Helm Chart Templating & Release Lifecycle Pipeline"
  run_tc "TC5.1" "lab5" 2 "Helm chart layout valid & passes 'helm lint --strict'"          tc5_1_helm_chart_structure_and_strict_lint
  run_tc "TC5.2" "lab5" 4 "Anti-hardcoding: --set overrides dynamically render templates"  tc5_2_helm_parameterization_anti_hardcoding
  run_tc "TC5.3" "lab5" 3 "Lifecycle [1/4]: Install v1 in sandbox creates Revision 1"      tc5_3_helm_sandbox_install_rev1
  run_tc "TC5.4" "lab5" 3 "Lifecycle [2/4]: Atomic upgrade to v2 creates Revision 2"       tc5_4_helm_sandbox_upgrade_rev2
  run_tc "TC5.5" "lab5" 3 "Lifecycle [3/4]: Rollback to v1 creates monotonic Revision 3"   tc5_5_helm_sandbox_rollback_rev3
  run_tc "TC5.6" "lab5" 3 "Lifecycle [4/4]: Uninstall cleanly removes all K8s orphans"     tc5_6_helm_sandbox_uninstall_and_orphan_check
}

run_suite_lab6() {
  log_suite "SUITE 6: Lab 6 — Observability, Alerting & Dashboards"
  run_tc "TC6.1" "lab6" 3 "Prometheus healthy & scraping >=2 UP targets"                   tc6_1_prometheus_health_and_targets
  run_tc "TC6.2" "lab6" 3 "PromQL queries return active app/host telemetry vectors"        tc6_2_prometheus_promql_metrics_coverage
  run_tc "TC6.3" "lab6" 4 "Prometheus alert rules cover latency & downtime/error rates"    tc6_3_prometheus_alert_rules_audit
  run_tc "TC6.4" "lab6" 3 "Grafana healthy with verified Prometheus datasource"            tc6_4_grafana_health_and_prometheus_datasource
  run_tc "TC6.5" "lab6" 4 "Grafana custom dashboard has >=4 panels with live PromQL"       tc6_5_grafana_dashboard_panels_audit
}

# ==============================================================================
# 5. REPORTING (TERMINAL SUMMARY, JSON & JUNIT XML)
# ==============================================================================
xml_escape() {
  # Also drops control characters (e.g. ANSI codes) that are invalid in XML
  printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037' \
    | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

write_json_report() {
  local out="$1"
  has_cmd jq || { log_warn "jq missing; cannot write JSON report"; return; }
  local items="[]" i
  for i in "${!RES_ID[@]}"; do
    items=$(jq \
      --arg id "${RES_ID[$i]}" --arg suite "${RES_SUITE[$i]}" --arg name "${RES_NAME[$i]}" \
      --arg status "${RES_STATUS[$i]}" --argjson pts "${RES_POINTS[$i]}" --argjson max "${RES_MAX[$i]}" \
      --argjson ms "${RES_MS[$i]}" --arg msg "${RES_MSG[$i]}" \
      '. + [{id:$id, suite:$suite, name:$name, status:$status, points:$pts, max_points:$max, duration_ms:$ms, message:$msg}]' \
      <<<"$items")
  done

  jq -n \
    --arg run_id "$RUN_ID" --arg ts "$(date +%Y-%m-%dT%H:%M:%S%z)" \
    --argjson passed "$TOTAL_PASSED" --argjson failed "$TOTAL_FAILED" --argjson skipped "$TOTAL_SKIPPED" \
    --argjson earned "$POINTS_EARNED" --argjson possible "$POINTS_POSSIBLE" \
    --argjson tests "$items" \
    '{run_id:$run_id, timestamp:$ts, summary:{passed:$passed, failed:$failed, skipped:$skipped, points_earned:$earned, points_possible:$possible}, tests:$tests}' \
    >"$out"
  log_info "JSON report written to: $out"
}

write_junit_report() {
  local out="$1" i
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    printf '<testsuite name="SSED-DevOps-Labs" tests="%d" failures="%d" skipped="%d" timestamp="%s">\n' \
      "${#RES_ID[@]}" "$TOTAL_FAILED" "$TOTAL_SKIPPED" "$(date +%Y-%m-%dT%H:%M:%S)"
    for i in "${!RES_ID[@]}"; do
      local sec; sec=$(awk "BEGIN {printf \"%.3f\", ${RES_MS[$i]}/1000}")
      printf '  <testcase classname="%s" name="%s: %s" time="%s">' \
        "$(xml_escape "${RES_SUITE[$i]}")" "$(xml_escape "${RES_ID[$i]}")" "$(xml_escape "${RES_NAME[$i]}")" "$sec"
      if [[ "${RES_STATUS[$i]}" == "FAIL" ]]; then
        printf '\n    <failure message="%s"/>\n  ' "$(xml_escape "${RES_MSG[$i]}")"
      elif [[ "${RES_STATUS[$i]}" == "SKIP" ]]; then
        printf '\n    <skipped message="%s"/>\n  ' "$(xml_escape "${RES_MSG[$i]}")"
      fi
      echo '</testcase>'
    done
    echo '</testsuite>'
  } >"$out"
  log_info "JUnit XML report written to: $out"
}

print_summary() {
  local pct=0
  (( POINTS_POSSIBLE > 0 )) && pct=$(( (POINTS_EARNED * 100) / POINTS_POSSIBLE ))
  printf "\n%s======================================================================%s\n" "$C_BLD" "$C_RST"
  printf "%s  FINAL VERIFICATION SCORECARD (%s)%s\n" "$C_BLD" "$RUN_ID" "$C_RST"
  printf "%s======================================================================%s\n" "$C_BLD" "$C_RST"
  printf "  Passed : %s%d%s   |   Failed : %s%d%s   |   Skipped : %s%d%s\n" \
    "$C_GRN" "$TOTAL_PASSED" "$C_RST" "$C_RED" "$TOTAL_FAILED" "$C_RST" "$C_YLW" "$TOTAL_SKIPPED" "$C_RST"
  printf "  Score  : %s%d / %d points (%d%%)%s\n" "$C_BLD" "$POINTS_EARNED" "$POINTS_POSSIBLE" "$pct" "$C_RST"
  printf "%s======================================================================%s\n" "$C_BLD" "$C_RST"
}

# ==============================================================================
# 6. CLI PARSING & MAIN ENTRYPOINT
# ==============================================================================
usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Options:
  -c, --config <file>        Load environment variables from config file (e.g., verify.env)
  -s, --suite <list>         Comma-separated suites: lab1,lab2,lab3,lab4,lab5,lab6 or all (default: all)
  -d, --allow-destructive    Enable active K8s Pod chaos kill & live Helm sandbox lifecycle tests
      --strict               Enforce stricter static checks (no :latest tags, mandatory .gitignore)
      --timeout <sec>        Per-test timeout in seconds (default: 90)
      --json <file>          Export structured JSON grading report
      --junit <file>         Export JUnit XML report for CI/CD (GitHub Actions / Jenkins)
  -v, --verbose              Print detailed stdout/stderr logs under each test case
  -h, --help                 Show this help message
EOF
}

need_value() {
  [[ $# -ge 2 && -n "$2" ]] || { echo "Option $1 requires a value" >&2; exit 2; }
}

# Load the config file first so that CLI flags take priority over it
load_config() {
  local args=("$@") i
  for (( i=0; i<${#args[@]}; i++ )); do
    if [[ "${args[$i]}" == "-c" || "${args[$i]}" == "--config" ]]; then
      CONFIG_FILE="${args[$((i+1))]:-}"
    fi
  done
  [[ -z "$CONFIG_FILE" ]] && return 0
  [[ -f "$CONFIG_FILE" ]] || { echo "Config file not found: $CONFIG_FILE" >&2; exit 2; }
  [[ "$CONFIG_FILE" == */* ]] || CONFIG_FILE="./$CONFIG_FILE"
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -c|--config)            need_value "$@"; shift 2 ;;
      -s|--suite)             need_value "$@"; TARGET_SUITES="$2"; shift 2 ;;
      -d|--allow-destructive) ALLOW_DESTRUCTIVE=true; shift ;;
      --strict)               STRICT_MODE=true; shift ;;
      --timeout)              need_value "$@"; TEST_TIMEOUT="$2"; shift 2 ;;
      --json)                 need_value "$@"; JSON_REPORT="$2"; shift 2 ;;
      --junit)                need_value "$@"; JUNIT_REPORT="$2"; shift 2 ;;
      -v|--verbose)           VERBOSE=true; shift ;;
      -h|--help)              usage; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; usage; exit 2 ;;
    esac
  done
}

main() {
  load_config "$@"
  parse_args "$@"

  log_info "Starting TaskFlow (SSED-ESE-Mock) Verification Framework v${SCRIPT_VERSION} (run=${RUN_ID})"
  log_info "Suites=${TARGET_SUITES} | Destructive=${ALLOW_DESTRUCTIVE} | Strict=${STRICT_MODE} | Timeout=${TEST_TIMEOUT}s"

  if [[ "$TARGET_SUITES" == "all" ]]; then
    TARGET_SUITES="lab1,lab2,lab3,lab4,lab5,lab6"
  fi

  local suites s
  IFS=',' read -ra suites <<<"$TARGET_SUITES"
  for s in "${suites[@]}"; do
    case "$s" in
      lab1) run_suite_lab1 ;;
      lab2) run_suite_lab2 ;;
      lab3) run_suite_lab3 ;;
      lab4) run_suite_lab4 ;;
      lab5) run_suite_lab5 ;;
      lab6) run_suite_lab6 ;;
      *) log_warn "Unknown suite '$s' ignored" ;;
    esac
  done

  (( ${#RES_ID[@]} > 0 )) || { echo "No tests were run; check --suite" >&2; exit 2; }

  print_summary
  [[ -n "$JSON_REPORT" ]] && write_json_report "$JSON_REPORT"
  [[ -n "$JUNIT_REPORT" ]] && write_junit_report "$JUNIT_REPORT"

  (( TOTAL_FAILED == 0 )) && exit 0 || exit 1
}

main "$@"
