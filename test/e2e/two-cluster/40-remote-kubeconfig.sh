# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
#!/usr/bin/env bash
# 40 — create the target namespace + arbiter-installer RBAC, mint a target SA
# token, and store a kubeconfig Secret in the SOURCE operator namespace. The
# kubeconfig points at the target server's Docker-network IP:6443 so the
# source operator pod can reach the target API across the shared network.
set -euo pipefail
# shellcheck source=test/e2e/two-cluster/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

for t in kubectl jq base64; do need "${t}"; done

TARGET_SERVER_IP="$(node_ip "$(target_server_node)")" \
  || die "could not discover target server Docker IP on ${DOCKER_NETWORK}"
TARGET_SERVER_URL="https://${TARGET_SERVER_IP}:6443"
log "target API server for the remote kubeconfig: ${TARGET_SERVER_URL}"

log "creating target namespace ${TARGET_NS} and source namespace ${OP_NS}"
kt create namespace "${TARGET_NS}" --dry-run=client -o yaml | kt apply -f -
ks create namespace "${OP_NS}" --dry-run=client -o yaml | ks apply -f -

log "applying arbiter-installer RBAC in the target cluster"
kt apply -f "${QUORUM_DIR}/manifests/arbiter-installer-rbac.yaml"

log "minting target ServiceAccount token"
TOKEN="$(kt -n "${TARGET_NS}" create token arbiter-installer --duration=24h)" \
  || die "failed to mint arbiter-installer token"
[ -n "${TOKEN}" ] || die "minted token is empty"

log "extracting target cluster CA for context ${TARGET_CONTEXT}"
KCFG_JSON="$(kubectl config view --raw -o json)"
TARGET_CLUSTER_NAME="$(printf '%s' "${KCFG_JSON}" \
  | jq -er --arg ctx "${TARGET_CONTEXT}" \
    '.contexts[] | select(.name == $ctx) | .context.cluster // empty')" \
  || die "context ${TARGET_CONTEXT} not found in kubeconfig"
CA_DATA="$(printf '%s' "${KCFG_JSON}" \
  | jq -r --arg c "${TARGET_CLUSTER_NAME}" \
    '.clusters[] | select(.name == $c) | .cluster["certificate-authority-data"] // empty')"
CA_FILE="$(printf '%s' "${KCFG_JSON}" \
  | jq -r --arg c "${TARGET_CLUSTER_NAME}" \
    '.clusters[] | select(.name == $c) | .cluster["certificate-authority"] // empty')"
if [ -n "${CA_DATA}" ]; then
  CA="${CA_DATA}"
elif [ -n "${CA_FILE}" ]; then
  [ -r "${CA_FILE}" ] || die "target CA file ${CA_FILE} is not readable"
  CA="$(base64_encode < "${CA_FILE}")"
else
  die "target cluster ${TARGET_CLUSTER_NAME} has no CA data in kubeconfig"
fi
[ -n "${CA}" ] || die "target CA is empty"

KCFG="$(mktemp)"
trap 'rm -f "${KCFG}"' EXIT
cat > "${KCFG}" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: ${TARGET_CONTEXT}
  cluster:
    server: ${TARGET_SERVER_URL}
    certificate-authority-data: ${CA}
contexts:
- name: ${TARGET_CONTEXT}
  context:
    cluster: ${TARGET_CONTEXT}
    user: arbiter-installer
    namespace: ${TARGET_NS}
current-context: ${TARGET_CONTEXT}
users:
- name: arbiter-installer
  user:
    token: ${TOKEN}
EOF

log "storing kubeconfig Secret 'external-arbiter' in source namespace ${OP_NS}"
ks -n "${OP_NS}" create secret generic external-arbiter \
  --from-file=kubeconfig.yaml="${KCFG}" \
  --dry-run=client -o yaml | ks apply -f -

rm -f "${KCFG}"
trap - EXIT
log "remote kubeconfig ready"