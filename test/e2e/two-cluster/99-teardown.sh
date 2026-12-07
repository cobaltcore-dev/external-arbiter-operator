# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
#!/usr/bin/env bash
# 99 — tear down both k3d clusters and, only if this harness created it, the
# shared Docker network. KEEP_CLUSTER=1 leaves everything running for debug.
set -euo pipefail
# shellcheck source=test/e2e/two-cluster/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ "${KEEP_CLUSTER:-0}" = "1" ]; then
  log "KEEP_CLUSTER=1 — leaving ${SOURCE_CLUSTER}, ${TARGET_CLUSTER}, and ${DOCKER_NETWORK} running"
  exit 0
fi

if command -v k3d >/dev/null 2>&1; then
  for cluster in "${SOURCE_CLUSTER}" "${TARGET_CLUSTER}"; do
    if k3d cluster list -o json 2>/dev/null \
      | jq -e --arg n "${cluster}" '.[] | select(.name==$n)' >/dev/null 2>&1; then
      log "deleting k3d cluster ${cluster}"
      k3d cluster delete "${cluster}"
    fi
  done
else
  log "k3d not installed — skipping cluster deletion"
fi

# The network is shared and may have pre-existed. Only remove it when 00
# recorded its ID and the network with that exact ID still exists. This avoids
# deleting a different network that reused the name after a stale state file.
if [ -f "${NETWORK_STATE_FILE}" ]; then
  recorded_network_id="$(cat "${NETWORK_STATE_FILE}" 2>/dev/null || true)"
  current_network_id="$(docker_network_id || true)"
  if [ -z "${current_network_id}" ]; then
    log "Docker network ${DOCKER_NETWORK} no longer exists — nothing to delete"
  elif [ -z "${recorded_network_id}" ] \
    || [ "${current_network_id}" != "${recorded_network_id}" ]; then
    log "Docker network ${DOCKER_NETWORK} ID does not match recorded ownership — leaving it"
  elif command -v docker >/dev/null 2>&1; then
    log "deleting Docker network ${DOCKER_NETWORK} (created by this harness)"
    docker network rm "${current_network_id}" >/dev/null 2>&1 || true
  fi
else
  log "Docker network ${DOCKER_NETWORK} was not created by this harness — leaving it"
fi

rm -f "${VICTIM_FILE}"
if [ -n "${STATE_DIR}" ] && [ "${STATE_DIR}" != "/" ]; then
  rm -rf "${STATE_DIR}"
fi
log "teardown complete"