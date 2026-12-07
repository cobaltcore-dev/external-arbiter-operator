# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
#!/usr/bin/env bash
# 00 — bring up two k3d clusters on a shared Docker network and (in routed
# mode) program the service-CIDR routes that emulate an L3 service fabric.
set -euo pipefail
# shellcheck source=test/e2e/two-cluster/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

for t in docker k3d kubectl jq; do need "${t}"; done
docker info >/dev/null 2>&1 || die "docker daemon is not reachable"

mkdir -p "${STATE_DIR}"

cluster_exists() {
  k3d cluster list -o json 2>/dev/null \
    | jq -e --arg n "$1" '.[] | select(.name==$n)' >/dev/null 2>&1
}

if docker network inspect "${DOCKER_NETWORK}" >/dev/null 2>&1; then
  log "reusing Docker network ${DOCKER_NETWORK}"
  # A state file left by a different network is stale. Never let it authorize
  # teardown to delete a pre-existing network. A matching ID means a previous
  # run of this harness created this same network, so preserve ownership.
  if [ -f "${NETWORK_STATE_FILE}" ]; then
    recorded_network_id="$(cat "${NETWORK_STATE_FILE}" 2>/dev/null || true)"
    current_network_id="$(docker_network_id || true)"
    if [ -z "${recorded_network_id}" ] || [ -z "${current_network_id}" ] \
      || [ "${recorded_network_id}" != "${current_network_id}" ]; then
      log "removing stale network ownership state for ${DOCKER_NETWORK}"
      rm -f "${NETWORK_STATE_FILE}"
    fi
  fi
else
  log "creating Docker network ${DOCKER_NETWORK} (${DOCKER_SUBNET})"
  network_id="$(docker network create --subnet "${DOCKER_SUBNET}" "${DOCKER_NETWORK}")" \
    || die "failed to create Docker network ${DOCKER_NETWORK}"
  [ -n "${network_id}" ] || die "docker network create returned an empty ID"
  # Record the network ID so 99 only removes this exact network if it still
  # exists, never a different network that happens to reuse the name.
  printf '%s\n' "${network_id}" > "${NETWORK_STATE_FILE}"
fi

if cluster_exists "${SOURCE_CLUSTER}"; then
  log "k3d cluster ${SOURCE_CLUSTER} already exists — reusing"
else
  log "creating source k3d cluster ${SOURCE_CLUSTER} (1 server + 2 agents)"
  k3d cluster create "${SOURCE_CLUSTER}" \
    --network "${DOCKER_NETWORK}" \
    --api-port "${SOURCE_API_HOST}:${SOURCE_API_PORT}" \
    --agents 2 \
    --k3s-arg "--disable=traefik@server:0" \
    --k3s-arg "--disable=metrics-server@server:0" \
    --k3s-arg "--cluster-cidr=${SOURCE_POD_CIDR}@server:0" \
    --k3s-arg "--service-cidr=${SOURCE_SERVICE_CIDR}@server:0" \
    --k3s-arg "--cluster-dns=${SOURCE_CLUSTER_DNS}@server:0" \
    --wait
fi

if cluster_exists "${TARGET_CLUSTER}"; then
  log "k3d cluster ${TARGET_CLUSTER} already exists — reusing"
else
  log "creating target k3d cluster ${TARGET_CLUSTER} (1 server)"
  k3d cluster create "${TARGET_CLUSTER}" \
    --network "${DOCKER_NETWORK}" \
    --api-port "${TARGET_API_HOST}:${TARGET_API_PORT}" \
    --k3s-arg "--disable=traefik@server:0" \
    --k3s-arg "--disable=metrics-server@server:0" \
    --k3s-arg "--cluster-cidr=${TARGET_POD_CIDR}@server:0" \
    --k3s-arg "--service-cidr=${TARGET_SERVICE_CIDR}@server:0" \
    --k3s-arg "--cluster-dns=${TARGET_CLUSTER_DNS}@server:0" \
    --wait
fi

log "waiting for source nodes"
wait_for_nodes_ready "${SOURCE_CONTEXT}" 3 300 \
  || die "source cluster nodes did not become Ready"
ks get nodes -o wide

log "waiting for target node"
wait_for_nodes_ready "${TARGET_CONTEXT}" 1 300 \
  || die "target cluster node did not become Ready"
kt get nodes -o wide

SOURCE_SERVER_IP="$(node_ip "$(source_server_node)")" \
  || die "could not discover source server Docker IP on ${DOCKER_NETWORK}"
TARGET_SERVER_IP="$(node_ip "$(target_server_node)")" \
  || die "could not discover target server Docker IP on ${DOCKER_NETWORK}"
log "source server Docker IP: ${SOURCE_SERVER_IP}"
log "target server Docker IP: ${TARGET_SERVER_IP}"

verify_node_ip_command

case "${NETWORK_MODE}" in
  routed)
    add_service_routes
    ;;
  none)
    log "NETWORK_MODE=none — ensuring cross-cluster service routes are absent"
    delete_service_routes
    for node in $(source_nodes); do
      route_out=""
      if ! route_out="$(docker exec "${node}" ip route show "${TARGET_SERVICE_CIDR}" 2>/dev/null)"; then
        die "could not inspect ${TARGET_SERVICE_CIDR} route on ${node}"
      fi
      [ -z "${route_out}" ] \
        || die "route to ${TARGET_SERVICE_CIDR} still present on ${node} in NETWORK_MODE=none"
    done
    for node in $(target_nodes); do
      route_out=""
      if ! route_out="$(docker exec "${node}" ip route show "${SOURCE_SERVICE_CIDR}" 2>/dev/null)"; then
        die "could not inspect ${SOURCE_SERVICE_CIDR} route on ${node}"
      fi
      [ -z "${route_out}" ] \
        || die "route to ${SOURCE_SERVICE_CIDR} still present on ${node} in NETWORK_MODE=none"
    done
    ;;
  *)
    die "invalid NETWORK_MODE '${NETWORK_MODE}' (expected routed or none)"
    ;;
esac

# The API Service ClusterIP is the first address of the service CIDR. If the
# --service-cidr k3s flags did not take effect, these will be the defaults.
SOURCE_API_IP="$(ks -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')" \
  || die "could not read source kubernetes API Service"
TARGET_API_IP="$(kt -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')" \
  || die "could not read target kubernetes API Service"
EXPECTED_SOURCE_API_IP="$(first_host_in_cidr "${SOURCE_SERVICE_CIDR}")"
EXPECTED_TARGET_API_IP="$(first_host_in_cidr "${TARGET_SERVICE_CIDR}")"
[ "${SOURCE_API_IP}" = "${EXPECTED_SOURCE_API_IP}" ] \
  || die "source API ClusterIP is ${SOURCE_API_IP}, expected ${EXPECTED_SOURCE_API_IP} — service CIDR flag did not take effect"
[ "${TARGET_API_IP}" = "${EXPECTED_TARGET_API_IP}" ] \
  || die "target API ClusterIP is ${TARGET_API_IP}, expected ${EXPECTED_TARGET_API_IP} — service CIDR flag did not take effect"
log "verified API Service ClusterIPs: source=${SOURCE_API_IP} target=${TARGET_API_IP}"

log "two-cluster k3d topology is up (NETWORK_MODE=${NETWORK_MODE})"