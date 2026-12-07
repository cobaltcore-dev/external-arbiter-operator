# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
#!/usr/bin/env bash
# run.sh — two-cluster network-path e2e.
#
#   bash test/e2e/two-cluster/run.sh                 # routed full proof
#   NETWORK_MODE=none bash .../run.sh                # partition case
#   NEGATIVE_CONTROL=1 bash .../run.sh               # kill 2 source mons
#   KEEP_CLUSTER=1 bash .../run.sh                   # leave both clusters up
#
# Brings up source + target k3d clusters, reuses the quorum harness for source
# Rook/Ceph/operator setup and mon-kill assertions, and gates on the real
# cross-cluster data path (55-network-check.sh) plus ext-* quorum voting.
# Needs docker + k3d + kubectl (>=1.23) + jq + helm + base64.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/e2e/two-cluster/lib.sh
source "${HERE}/lib.sh"

if [ "${NETWORK_MODE}" = "none" ] && [ "${NEGATIVE_CONTROL:-0}" = "1" ]; then
  die "NEGATIVE_CONTROL=1 cannot be combined with NETWORK_MODE=none: the partition case already has no arbiter quorum; use NETWORK_MODE=routed for the two-mon-kill control"
fi

for t in docker k3d kubectl jq helm base64; do need "${t}"; done

# `kubectl wait --for=jsonpath=` (used by quorum steps 20/50) needs >= 1.23.
kube_minor="$(kubectl version --client -o json 2>/dev/null \
  | jq -r '.clientVersion.minor | gsub("[^0-9]";"")' 2>/dev/null || echo 0)"
[ "${kube_minor:-0}" -ge 23 ] 2>/dev/null \
  || die "kubectl >= 1.23 required for 'wait --for=jsonpath' (got minor '${kube_minor}')"

cleanup() { bash "${HERE}/99-teardown.sh" || true; }
trap cleanup EXIT

bash "${HERE}/00-k3d-up.sh"

# The reused quorum steps use the ambient kubectl context, so make source
# current. Our own steps use ks/kt and are context-independent.
log "switching current kubectl context to ${SOURCE_CONTEXT}"
kubectl config use-context "${SOURCE_CONTEXT}" >/dev/null \
  || die "could not switch kubectl context to ${SOURCE_CONTEXT}"

# quorum 30 imports the operator image into ${CLUSTER}; 70/80 exchange the
# victim list through ${VICTIM_FILE}. Keep the standalone quorum files
# unchanged by supplying these through the environment.
export CLUSTER="${SOURCE_CLUSTER}"
export NEGATIVE_CONTROL="${NEGATIVE_CONTROL:-0}"
export KILL_SETTLE="${KILL_SETTLE:-30}"
export VICTIM_FILE
export NETWORK_MODE

log "reusing quorum source setup: Rook, loop devices, CephCluster, operator"
bash "${QUORUM_DIR}/10-rook-install.sh"
bash "${QUORUM_DIR}/15-osd-loopdev.sh"
bash "${QUORUM_DIR}/20-cephcluster.sh"
bash "${QUORUM_DIR}/30-operator-deploy.sh"

bash "${HERE}/40-remote-kubeconfig.sh"
bash "${HERE}/50-apply-arbiter.sh"
bash "${HERE}/55-network-check.sh"

if [ "${NETWORK_MODE}" = "none" ]; then
  bash "${HERE}/65-assert-partitioned.sh"
  log "ALL PASS — two-cluster partition case proven (NETWORK_MODE=none)"
  exit 0
fi

bash "${HERE}/60-wait-for-quorum.sh"
bash "${QUORUM_DIR}/60-assert-baseline.sh"
bash "${QUORUM_DIR}/70-kill-mon.sh"
bash "${QUORUM_DIR}/80-assert-survival.sh"

log "ALL PASS — two-cluster network path and arbiter quorum survival proven"