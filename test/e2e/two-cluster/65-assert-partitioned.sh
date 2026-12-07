# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
#!/usr/bin/env bash
# 65 — NETWORK_MODE=none only. Prove the partition is real: the source Ceph
# quorum still has exactly its 3 source voters and the external arbiter is not
# voting. Also logs control-plane health so a Ready RemoteArbiter / available
# target Deployment is exposed as a false positive, not accepted as proof.
set -euo pipefail
# shellcheck source=test/e2e/two-cluster/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ "${NETWORK_MODE}" != "none" ]; then
  log "NETWORK_MODE=${NETWORK_MODE} — partition assertion only applies to none; skipping"
  exit 0
fi

PARTITION_SETTLE="${PARTITION_SETTLE:-30}"
log "waiting ${PARTITION_SETTLE}s for the partition to settle"
sleep "${PARTITION_SETTLE}"

# Control-plane health is deliberately logged, not trusted. The operator can
# reach the target API over the Docker network and may report Ready even though
# no Ceph traffic crosses the missing service routes.
STATE="$(remote_arbiter_state)"
if target_deployment_available; then AVAILABLE="true"; else AVAILABLE="false"; fi
log "control-plane health (NOT voting proof): RemoteArbiter state='${STATE:-<empty>}', target Deployment available=${AVAILABLE}"
if [ -f "${ARBITER_STATE_FILE}" ]; then
  log "state recorded by 50-apply-arbiter.sh: $(tr '\n' ' ' < "${ARBITER_STATE_FILE}")"
fi

Q="$(source_quorum_json)" || die "could not read source quorum_status"
NAMES="$(printf '%s' "${Q}" | jq -r '.quorum_names[]')"
N="$(printf '%s' "${Q}" | jq -r '.quorum_names | length')"
A="$(printf '%s' "${Q}" | jq -r '[.quorum_names[] | select(startswith("ext-"))] | length')"
log "source quorum voters: $(printf '%s' "${Q}" | jq -c '.quorum_names')"

[ "${N}" -eq 3 ] \
  || die "expected exactly 3 source voters during partition, got ${N}: ${NAMES//$'\n'/ }"
[ "${A}" -eq 0 ] \
  || die "ext-* voter is present despite NETWORK_MODE=none: ${NAMES//$'\n'/ }"

log "PASS: partition effective — 3 source voters, no ext-* voter (control-plane Ready=${STATE:-<empty>} is a false positive)"