# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
#!/usr/bin/env bash
# 50 — apply the RemoteCluster + RemoteArbiter CRs to the SOURCE cluster and
# verify the arbiter objects in the TARGET cluster. In routed mode Ready and
# Deployment availability are hard gates. In none mode they are only observed
# and recorded: a Ready control plane must not be mistaken for quorum voting.
set -euo pipefail
# shellcheck source=test/e2e/two-cluster/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

log "applying RemoteCluster + RemoteArbiter to source cluster ${SOURCE_CONTEXT}"
ks apply -f "${MANIFESTS}/remote-cluster.yaml"
ks apply -f "${MANIFESTS}/remote-arbiter.yaml"

log "waiting for the target Service and Deployment to exist"
wait_until "target arbiter Service" 180 5 target_service_exists \
  || die "arbiter Service was not created in ${TARGET_CONTEXT}/${TARGET_NS}"
wait_until "target arbiter Deployment" 180 5 target_deployment_exists \
  || die "arbiter Deployment was not created in ${TARGET_CONTEXT}/${TARGET_NS}"

record_arbiter_state() {
  local state available
  state="$(remote_arbiter_state)"
  if target_deployment_available; then available="true"; else available="false"; fi
  mkdir -p "${STATE_DIR}"
  printf 'remote_arbiter_state=%s\ntarget_deployment_available=%s\n' \
    "${state}" "${available}" > "${ARBITER_STATE_FILE}"
  log "recorded RemoteArbiter state='${state:-<empty>}', target deployment available=${available}"
}

if [ "${NETWORK_MODE}" = "routed" ]; then
  log "waiting for RemoteArbiter state=Ready (up to 5m)"
  wait_until "RemoteArbiter Ready" 300 5 remote_arbiter_ready \
    || { ks -n "${OP_NS}" get remotearbiter/external-arbiter -o yaml || true; \
         die "RemoteArbiter did not reach Ready in routed mode"; }

  log "waiting for the target arbiter Deployment to become available"
  wait_until "target arbiter Deployment available" 300 5 target_deployment_available \
    || { kt -n "${TARGET_NS}" get deploy -l "${ARBITER_LABEL}" -o wide || true; \
         die "target arbiter Deployment did not become available in routed mode"; }
  record_arbiter_state
  log "arbiter deployed and Ready in the target cluster"
else
  # The target API is reachable over the Docker network even without service
  # routes, so the operator may well create the Service/Deployment and report
  # Ready. That is a control-plane false positive: 65 proves ext-* is absent
  # from source quorum. Observe, record, and continue.
  log "NETWORK_MODE=none — observing (not gating on) control-plane health"
  wait_until "RemoteArbiter Ready (observational)" 60 5 remote_arbiter_ready || true
  wait_until "target Deployment available (observational)" 60 5 target_deployment_available || true
  record_arbiter_state
  log "continuing without requiring Ready/available (partition case)"
fi