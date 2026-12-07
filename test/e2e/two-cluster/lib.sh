# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash
# shellcheck disable=SC2034  # vars are consumed by the scripts that source this file
# Shared config + helpers for the two-cluster network-path e2e harness.
# Sourced by every numbered step and by run.sh. No side effects on source.

# --- topology -------------------------------------------------------------
SOURCE_CLUSTER="${SOURCE_CLUSTER:-arbiter-source}"
TARGET_CLUSTER="${TARGET_CLUSTER:-arbiter-target}"
SOURCE_CONTEXT="${SOURCE_CONTEXT:-k3d-${SOURCE_CLUSTER}}"
TARGET_CONTEXT="${TARGET_CONTEXT:-k3d-${TARGET_CLUSTER}}"

DOCKER_NETWORK="${DOCKER_NETWORK:-arbiter-two-cluster-net}"
DOCKER_SUBNET="${DOCKER_SUBNET:-172.30.0.0/16}"

SOURCE_POD_CIDR="${SOURCE_POD_CIDR:-10.42.0.0/16}"
SOURCE_SERVICE_CIDR="${SOURCE_SERVICE_CIDR:-10.43.0.0/16}"
SOURCE_CLUSTER_DNS="${SOURCE_CLUSTER_DNS:-10.43.0.10}"
SOURCE_API_HOST="${SOURCE_API_HOST:-127.0.0.1}"
SOURCE_API_PORT="${SOURCE_API_PORT:-16443}"

TARGET_POD_CIDR="${TARGET_POD_CIDR:-10.44.0.0/16}"
TARGET_SERVICE_CIDR="${TARGET_SERVICE_CIDR:-10.45.0.0/16}"
TARGET_CLUSTER_DNS="${TARGET_CLUSTER_DNS:-10.45.0.10}"
TARGET_API_HOST="${TARGET_API_HOST:-127.0.0.1}"
TARGET_API_PORT="${TARGET_API_PORT:-16444}"

# These are fixed because the reused quorum manifests and the two-cluster
# manifests hardcode the same namespaces.
ROOK_NS="rook-ceph"
OP_NS="arbiter-operator"
TARGET_NS="external-arbiter"

# NETWORK_MODE=routed programs the service-CIDR routes that emulate an L3
# service-network fabric. NETWORK_MODE=none leaves them absent so the same
# checks become a partition/negative-environment assertion.
NETWORK_MODE="${NETWORK_MODE:-routed}"
NETCHECK_IMAGE="${NETCHECK_IMAGE:-busybox:1.36}"

ARBITER_LABEL="ceph.cobaltcore.sap.com/lookup=external-arbiter"

# Where 70-kill-mon.sh records killed source mon ids for 80 to assert absent.
# Unique to this harness so it never collides with the quorum harness.
VICTIM_FILE="${VICTIM_FILE:-${TMPDIR:-/tmp}/arbiter-two-cluster-e2e-victims}"
STATE_DIR="${STATE_DIR:-${TMPDIR:-/tmp}/arbiter-two-cluster-e2e}"
NETWORK_STATE_FILE="${STATE_DIR}/network-created"
ARBITER_STATE_FILE="${STATE_DIR}/arbiter-state"

# Repo layout. This file lives in test/e2e/two-cluster/. Allow REPO_ROOT and
# QUORUM_DIR to be supplied by the caller, defaulting to this checkout.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "${HERE}/../../.." && pwd)}"
QUORUM_DIR="${QUORUM_DIR:-${REPO_ROOT}/test/e2e/quorum}"
MANIFESTS="${HERE}/manifests"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31mFAIL: %s\033[0m\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "required tool not found: $1"; }

# Context-bound kubectl wrappers. All source-side quorum scripts run with the
# ambient context; our scripts always select the right cluster explicitly.
ks() { kubectl --context "${SOURCE_CONTEXT}" "$@"; }
kt() { kubectl --context "${TARGET_CONTEXT}" "$@"; }

# Host-side timeout (macOS base has none; coreutils provides gtimeout).
TIMEOUT_BIN="$(command -v timeout || command -v gtimeout || true)"

base64_encode() { base64 | tr -d '\n'; }

# Decode base64 without probing decoder options through a pipe (which is
# fragile under pipefail when a reader exits early). Test actual decode
# behavior so GNU coreutils and BSD/macOS base64 are both handled.
base64_decode() {
  if [ "$(base64 --decode <<< 'QQ==' 2>/dev/null)" = "A" ]; then
    base64 --decode
  elif [ "$(base64 -D <<< 'QQ==' 2>/dev/null)" = "A" ]; then
    base64 -D
  else
    printf 'base64_decode: no working base64 decoder found\n' >&2
    return 1
  fi
}

# --- node discovery -------------------------------------------------------

# Only k3s server/agent containers are nodes. The k3d server load-balancer
# container also matches the cluster name prefix but may not ship `ip`.
source_nodes() {
  local node
  docker ps --filter "name=^/k3d-${SOURCE_CLUSTER}-" --format '{{.Names}}' 2>/dev/null \
    | while IFS= read -r node; do
        case "${node}" in
          "k3d-${SOURCE_CLUSTER}-server-"*|"k3d-${SOURCE_CLUSTER}-agent-"*) printf '%s\n' "${node}" ;;
        esac
      done | sort
}

target_nodes() {
  local node
  docker ps --filter "name=^/k3d-${TARGET_CLUSTER}-" --format '{{.Names}}' 2>/dev/null \
    | while IFS= read -r node; do
        case "${node}" in
          "k3d-${TARGET_CLUSTER}-server-"*|"k3d-${TARGET_CLUSTER}-agent-"*) printf '%s\n' "${node}" ;;
        esac
      done | sort
}

source_server_node() { printf 'k3d-%s-server-0\n' "${SOURCE_CLUSTER}"; }
target_server_node() { printf 'k3d-%s-server-0\n' "${TARGET_CLUSTER}"; }

# IP of a k3d node container on the shared Docker network. Uses docker
# inspect JSON (not a hand-built Go template) so network names are safe.
node_ip() {
  local node="$1" ip
  ip="$(docker inspect "${node}" 2>/dev/null \
    | jq -er --arg net "${DOCKER_NETWORK}" \
      '.[0].NetworkSettings.Networks[$net].IPAddress // empty')" || return 1
  [ -n "${ip}" ] || return 1
  printf '%s\n' "${ip}"
}

# Current ID of the shared Docker network, or non-zero if it does not exist.
docker_network_id() {
  local network="${1:-${DOCKER_NETWORK}}"
  docker network inspect "${network}" 2>/dev/null \
    | jq -er '.[0].Id // empty'
}

# ip_in_cidr IPv4 CIDR — true when the address belongs to the network.
ip_in_cidr() {
  local ip="$1" cidr="$2" a b c d na nb nc nd prefix ip_num net_num shift
  IFS=. read -r a b c d <<< "${ip}"
  IFS=. read -r na nb nc nd <<< "${cidr%/*}"
  prefix="${cidr#*/}"
  case "${prefix}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${prefix}" -le 32 ] || return 1
  [ "${prefix}" -eq 0 ] && return 0
  ip_num=$(( (a << 24) | (b << 16) | (c << 8) | d ))
  net_num=$(( (na << 24) | (nb << 16) | (nc << 8) | nd ))
  shift=$((32 - prefix))
  [ $(( ip_num >> shift )) -eq $(( net_num >> shift )) ]
}

# --- service-CIDR routes --------------------------------------------------

add_service_routes() {
  local source_server_ip target_server_ip node
  source_server_ip="$(node_ip "$(source_server_node)")" \
    || die "cannot find source server IP on Docker network ${DOCKER_NETWORK}"
  target_server_ip="$(node_ip "$(target_server_node)")" \
    || die "cannot find target server IP on Docker network ${DOCKER_NETWORK}"

  log "routing ${TARGET_SERVICE_CIDR} via target server ${target_server_ip} on every source node"
  for node in $(source_nodes); do
    docker exec "${node}" ip route replace "${TARGET_SERVICE_CIDR}" via "${target_server_ip}" \
      || die "failed to add ${TARGET_SERVICE_CIDR} route on ${node}"
  done

  log "routing ${SOURCE_SERVICE_CIDR} via source server ${source_server_ip} on the target server"
  docker exec "$(target_server_node)" ip route replace "${SOURCE_SERVICE_CIDR}" via "${source_server_ip}" \
    || die "failed to add ${SOURCE_SERVICE_CIDR} route on $(target_server_node)"
}

delete_service_routes() {
  local node
  for node in $(source_nodes); do
    docker exec "${node}" ip route flush "${TARGET_SERVICE_CIDR}" >/dev/null 2>&1 || true
  done
  for node in $(target_nodes); do
    docker exec "${node}" ip route flush "${SOURCE_SERVICE_CIDR}" >/dev/null 2>&1 || true
  done
}

verify_node_ip_command() {
  local node
  for node in $(source_nodes) $(target_nodes); do
    docker exec "${node}" ip route show >/dev/null 2>&1 \
      || die "'docker exec ${node} ip' failed — is iproute2 present in the k3s image?"
  done
}

# --- source Ceph helpers --------------------------------------------------

source_toolbox_pod() {
  local pod
  pod="$(ks -n "${ROOK_NS}" get pod -l app=rook-ceph-tools -o name 2>/dev/null | head -1)"
  [ -n "${pod}" ] || return 1
  printf '%s\n' "${pod}"
}

# Run a ceph command in the source toolbox with bounded timeouts so a
# lost-quorum cluster fails fast instead of hanging. External timeout cannot
# execute the `ks` shell function, so the timed path invokes the kubectl binary
# directly with the source context.
source_ceph_exec() {
  local tb
  tb="$(source_toolbox_pod)" || die "no rook-ceph-tools pod in ${SOURCE_CONTEXT}"
  if [ -n "${TIMEOUT_BIN}" ]; then
    "${TIMEOUT_BIN}" 60 kubectl --context "${SOURCE_CONTEXT}" --request-timeout=60s \
      -n "${ROOK_NS}" exec "${tb}" -- "$@" --connect-timeout 15
  else
    kubectl --context "${SOURCE_CONTEXT}" --request-timeout=60s \
      -n "${ROOK_NS}" exec "${tb}" -- "$@" --connect-timeout 15
  fi
}

source_quorum_json() { source_ceph_exec ceph quorum_status --format json; }

# Read ROOK_CEPH_MON_HOST from a source mon Deployment's secret ref and
# decode the mon_host value. Prints the raw mon_host string.
source_mon_host() {
  local deploy env_json secret key value
  deploy="$(ks -n "${ROOK_NS}" get deploy -l app=rook-ceph-mon -o name 2>/dev/null | head -1)"
  [ -n "${deploy}" ] || { printf 'no source mon Deployment found\n' >&2; return 1; }

  env_json="$(ks -n "${ROOK_NS}" get "${deploy}" -o json 2>/dev/null | jq -c '
    [ .spec.template.spec.containers[]?.env[]?,
      .spec.template.spec.initContainers[]?.env[]?
      | select(.name == "ROOK_CEPH_MON_HOST") ][0] // empty')"
  [ -n "${env_json}" ] || { printf 'ROOK_CEPH_MON_HOST not found on %s\n' "${deploy}" >&2; return 1; }

  secret="$(printf '%s' "${env_json}" | jq -r '.valueFrom.secretKeyRef.name // empty')"
  key="$(printf '%s' "${env_json}" | jq -r '.valueFrom.secretKeyRef.key // empty')"
  if [ -n "${secret}" ] && [ -n "${key}" ]; then
    ks -n "${ROOK_NS}" get secret "${secret}" -o json 2>/dev/null \
      | jq -er --arg k "${key}" '.data[$k] // empty' \
      | base64_decode
    return 0
  fi

  value="$(printf '%s' "${env_json}" | jq -r '.value // empty')"
  [ -n "${value}" ] || { printf 'ROOK_CEPH_MON_HOST has no secret ref or value\n' >&2; return 1; }
  printf '%s' "${value}"
}

# Normalize a mon_host string into unique IPv4:port lines. Handles Rook's
# msgr2 form: [v2:10.0.0.1:3300,v1:10.0.0.1:6789].
mon_host_endpoints() {
  local raw="${1:-}" endpoints
  [ -n "${raw}" ] || return 1
  endpoints="$(printf '%s' "${raw}" | tr ',' '\n' \
    | sed -e 's/\[//g' -e 's/\]//g' -e 's/^v[12]://' \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$' \
    | sort -u)"
  [ -n "${endpoints}" ] || return 1
  printf '%s\n' "${endpoints}"
}

# --- target arbiter helpers ----------------------------------------------

target_arbiter_service_json() {
  kt -n "${TARGET_NS}" get svc -l "${ARBITER_LABEL}" -o json 2>/dev/null
}

target_arbiter_service_ip() {
  target_arbiter_service_json | jq -er '
    [ .items[]? | select(.spec.clusterIP != null and .spec.clusterIP != "" and .spec.clusterIP != "None") ][0].spec.clusterIP // empty'
}

target_arbiter_service_ports() {
  target_arbiter_service_json | jq -r '[.items[0].spec.ports[]?.port] | unique | .[]'
}

target_arbiter_public_addr() {
  kt -n "${TARGET_NS}" get deploy -l "${ARBITER_LABEL}" -o json 2>/dev/null | jq -er '
    [ .items[]?.spec.template.spec.containers[]?.args[]?
      | select(startswith("--public-addr="))
      | sub("^--public-addr="; "") ][0] // empty'
}

target_arbiter_pod() {
  kt -n "${TARGET_NS}" get pod -l "${ARBITER_LABEL}" -o json 2>/dev/null | jq -er '
    [ .items[]?
      | select(.metadata.deletionTimestamp == null)
      | select(.status.phase == "Running")
      | .metadata.name ][0] // empty'
}

target_service_exists() {
  kt -n "${TARGET_NS}" get svc -l "${ARBITER_LABEL}" -o name 2>/dev/null | grep -q .
}

target_deployment_exists() {
  kt -n "${TARGET_NS}" get deploy -l "${ARBITER_LABEL}" -o name 2>/dev/null | grep -q .
}

target_deployment_available() {
  kt -n "${TARGET_NS}" get deploy -l "${ARBITER_LABEL}" -o json 2>/dev/null | jq -e '
    (.items | length > 0) and
    (all(.items[]; ((.status.availableReplicas // 0) >= 1) and ((.status.unavailableReplicas // 0) == 0)))' >/dev/null
}

remote_arbiter_state() {
  ks -n "${OP_NS}" get remotearbiter/external-arbiter -o jsonpath='{.status.state}' 2>/dev/null || true
}

remote_arbiter_ready() {
  [ "$(remote_arbiter_state)" = "Ready" ]
}

# --- network probes -------------------------------------------------------

# tcp_check_from_pod CONTEXT NAMESPACE POD HOST PORT [TIMEOUT]
# Uses bash /dev/tcp inside the target pod. Host-side timeout bounds the
# check even when the network blackholes the SYN.
tcp_check_from_pod() {
  local context="$1" ns="$2" pod="$3" host="$4" port="$5" t="${6:-5}"
  if [ -n "${TIMEOUT_BIN}" ]; then
    "${TIMEOUT_BIN}" "$((t + 10))" kubectl --context "${context}" --request-timeout="$((t + 5))s" \
      -n "${ns}" exec "${pod}" -- bash -c "exec 3<>/dev/tcp/${host}/${port}"
  else
    kubectl --context "${context}" --request-timeout="$((t + 5))s" \
      -n "${ns}" exec "${pod}" -- bash -c "exec 3<>/dev/tcp/${host}/${port}"
  fi
}

# tcp_check_from_busybox CONTEXT NAMESPACE POD HOST PORT [TIMEOUT]
# Uses busybox nc, whose -w bounds the connect attempt.
tcp_check_from_busybox() {
  local context="$1" ns="$2" pod="$3" host="$4" port="$5" t="${6:-5}"
  if [ -n "${TIMEOUT_BIN}" ]; then
    "${TIMEOUT_BIN}" "$((t + 10))" kubectl --context "${context}" --request-timeout="$((t + 5))s" \
      -n "${ns}" exec "${pod}" -- nc -z -w "${t}" "${host}" "${port}"
  else
    kubectl --context "${context}" --request-timeout="$((t + 5))s" \
      -n "${ns}" exec "${pod}" -- nc -z -w "${t}" "${host}" "${port}"
  fi
}

# --- wait helpers ---------------------------------------------------------

wait_until() {
  local description="$1" timeout="$2" interval="$3"
  shift 3
  local deadline=$(( $(date +%s) + timeout ))
  while [ "$(date +%s)" -lt "${deadline}" ]; do
    if "$@"; then
      return 0
    fi
    sleep "${interval}"
  done
  log "timed out waiting for ${description}"
  return 1
}

nodes_ready() {
  local context="$1" expected="$2"
  kubectl --context "${context}" get nodes -o json 2>/dev/null | jq -e --argjson expected "${expected}" '
    [ .items[]
      | select([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length > 0)
    ] | length == $expected' >/dev/null
}

wait_for_nodes_ready() {
  local context="$1" expected="$2" timeout="${3:-300}"
  wait_until "${expected} node(s) Ready in ${context}" "${timeout}" 5 nodes_ready "${context}" "${expected}"
}

# first host address of an IPv4 CIDR, e.g. 10.43.0.0/16 -> 10.43.0.1
first_host_in_cidr() {
  printf '%s.1\n' "$(printf '%s' "${1%/*}" | cut -d. -f1-3)"
}