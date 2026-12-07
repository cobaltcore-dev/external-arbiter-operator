# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
#!/usr/bin/env bash
# 60 — poll source ceph quorum until the external arbiter has actually joined
# as a voting member. The quorum harness's 60-assert-baseline.sh is one-shot;
# this retry gate compensates for the arbiter's asynchronous join.
set -euo pipefail
# shellcheck source=test/e2e/two-cluster/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

QUORUM_WAIT_TIMEOUT="${QUORUM_WAIT_TIMEOUT:-600}"
QUORUM_WAIT_INTERVAL="${QUORUM_WAIT_INTERVAL:-10}"
deadline=$(( $(date +%s) + QUORUM_WAIT_TIMEOUT ))
Q=""

log "waiting up to ${QUORUM_WAIT_TIMEOUT}s for 4 voters including ext-* in source quorum"
while [ "$(date +%s)" -lt "${deadline}" ]; do
  if Q="$(source_quorum_json 2>/dev/null)" \
    && printf '%s' "${Q}" | jq -e '
      (.quorum_names | length == 4) and
      ([.quorum_names[] | select(startswith("ext-"))] | length >= 1)' >/dev/null 2>&1; then
    log "PASS: source quorum has 4 voters including the arbiter: $(printf '%s' "${Q}" | jq -c '.quorum_names')"
    exit 0
  fi
  sleep "${QUORUM_WAIT_INTERVAL}"
done

log "last quorum_status: ${Q:-<unavailable>}"
log "source ceph status:"
source_ceph_exec ceph -s 2>&1 || true
log "RemoteArbiter status:"
ks -n "${OP_NS}" get remotearbiter/external-arbiter -o yaml 2>&1 || true
log "target arbiter pods:"
kt -n "${TARGET_NS}" get pods -o wide 2>&1 || true

die "timed out after ${QUORUM_WAIT_TIMEOUT}s waiting for 4 voters including ext-*"
