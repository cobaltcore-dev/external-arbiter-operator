# Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
# SPDX-License-Identifier: Apache-2.0
#!/usr/bin/env bash
# 55 — decisive network-path gate. Proves the two data-plane directions:
#   target -> source: the arbiter's copied mon_host endpoints (source mons)
#   source -> target: the arbiter Service ClusterIP / --public-addr
# In routed mode every probe must succeed. In none mode every probe must fail;
# partial reachability is a failure. This is the check that distinguishes a
# real cross-cluster path from a merely Ready control plane.
set -euo pipefail
# shellcheck source=test/e2e/two-cluster/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need jq

log "deriving source mon_host endpoints"
MON_HOST="$(source_mon_host)" || die "could not read source mon_host"
ENDPOINTS="$(mon_host_endpoints "${MON_HOST}")" \
  || die "could not parse IP:port endpoints from mon_host: ${MON_HOST}"
log "source mon_host: ${MON_HOST}"
log "all mon_host endpoints:"
printf '    %s\n' ${ENDPOINTS}

# Once the arbiter joins, the source mon_host can also contain the ext-*
# endpoint. Keep only endpoints in the source service CIDR for the
# target -> source direction. The ext/target endpoint is exercised only in the
# source -> target section below.
SOURCE_ENDPOINTS=""
for ep in ${ENDPOINTS}; do
  host="${ep%:*}"
  if ip_in_cidr "${host}" "${SOURCE_SERVICE_CIDR}"; then
    SOURCE_ENDPOINTS="${SOURCE_ENDPOINTS}${SOURCE_ENDPOINTS:+ }${ep}"
  else
    log "excluding non-source mon_host endpoint from target -> source probes: ${ep}"
  fi
done
[ -n "${SOURCE_ENDPOINTS}" ] \
  || die "no source mon endpoints remain after filtering: ${MON_HOST}"
log "source mon endpoints (target -> source probes):"
printf '    %s\n' ${SOURCE_ENDPOINTS}

TARGET_IP="$(target_arbiter_service_ip)" \
  || die "target arbiter Service ClusterIP not found in ${TARGET_CONTEXT}/${TARGET_NS}"
log "target arbiter Service ClusterIP: ${TARGET_IP}"

if target_deployment_exists; then
  TARGET_PUBLIC="$(target_arbiter_public_addr || true)"
  [ -n "${TARGET_PUBLIC}" ] \
    || die "target Deployment exists but its --public-addr could not be read"
  [ "${TARGET_PUBLIC}" = "${TARGET_IP}" ] \
    || die "target public address ${TARGET_PUBLIC} != Service ClusterIP ${TARGET_IP}"
  log "target public address matches Service ClusterIP: ${TARGET_PUBLIC}"
else
  log "target Deployment does not exist; skipping public-address equality assertion"
fi

TARGET_PORTS="$(target_arbiter_service_ports || true)"
log "target arbiter Service ports: $(printf '%s' "${TARGET_PORTS}" | tr '\n' ' ')"
SOURCE_TARGET_PORTS="3300"
if printf '%s\n' "${TARGET_PORTS}" | grep -qx '6789'; then
  SOURCE_TARGET_PORTS="${SOURCE_TARGET_PORTS} 6789"
fi

# Target-originated probes: prefer the running arbiter mon pod, otherwise a
# temporary busybox pod in the target namespace.
NETCHECK_POD=""
cleanup_netcheck() {
  if [ -n "${NETCHECK_POD}" ]; then
    kt -n "${TARGET_NS}" delete pod "${NETCHECK_POD}" \
      --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
}
trap cleanup_netcheck EXIT

ARBITER_POD="$(target_arbiter_pod || true)"
if [ -n "${ARBITER_POD}" ]; then
  log "using running arbiter mon pod ${ARBITER_POD} for target-originated checks"
  target_check() { tcp_check_from_pod "${TARGET_CONTEXT}" "${TARGET_NS}" "${ARBITER_POD}" "$1" "$2"; }
else
  NETCHECK_POD="two-cluster-netcheck-$$"
  log "no running arbiter mon pod; creating temporary netcheck pod ${NETCHECK_POD}"
  kt -n "${TARGET_NS}" delete pod "${NETCHECK_POD}" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  kt -n "${TARGET_NS}" run "${NETCHECK_POD}" \
    --image="${NETCHECK_IMAGE}" --restart=Never --command -- sleep 3600 >/dev/null
  kt -n "${TARGET_NS}" wait --for=condition=Ready "pod/${NETCHECK_POD}" --timeout=120s >/dev/null \
    || die "temporary netcheck pod did not become Ready"
  target_check() { tcp_check_from_busybox "${TARGET_CONTEXT}" "${TARGET_NS}" "${NETCHECK_POD}" "$1" "$2"; }
fi

SOURCE_TB="$(source_toolbox_pod)" || die "no source rook-ceph-tools pod"
source_check() { tcp_check_from_pod "${SOURCE_CONTEXT}" "${ROOK_NS}" "${SOURCE_TB}" "$1" "$2"; }

# Sanity-check the probe mechanisms before trusting any cross-cluster result.
# The API Service ClusterIP is the first host in each service CIDR. Positive
# local controls must succeed and negative loopback controls must fail; this
# prevents none-mode from passing just because exec/bash/nc is broken.
SOURCE_API_IP="$(first_host_in_cidr "${SOURCE_SERVICE_CIDR}")"
TARGET_API_IP="$(first_host_in_cidr "${TARGET_SERVICE_CIDR}")"
log "probe sanity controls (local, must not depend on cross-cluster routes)"
if source_check "${SOURCE_API_IP}" 443; then
  log "source positive control REACHABLE as expected: source toolbox -> ${SOURCE_API_IP}:443"
else
  die "source probe mechanism broken: local positive control ${SOURCE_API_IP}:443 failed"
fi
if source_check 127.0.0.1 1; then
  die "source probe mechanism broken: local negative control 127.0.0.1:1 unexpectedly reachable"
else
  log "source negative control UNREACHABLE as expected: source toolbox -> 127.0.0.1:1"
fi
if target_check "${TARGET_API_IP}" 443; then
  log "target positive control REACHABLE as expected: target probe -> ${TARGET_API_IP}:443"
else
  die "target probe mechanism broken: local positive control ${TARGET_API_IP}:443 failed"
fi
if target_check 127.0.0.1 1; then
  die "target probe mechanism broken: local negative control 127.0.0.1:1 unexpectedly reachable"
else
  log "target negative control UNREACHABLE as expected: target probe -> 127.0.0.1:1"
fi

reachable=0
failures=0
run_check() {
  local direction="$1" endpoint="$2"
  shift 2
  if "$@"; then
    printf '  \033[1;32mREACHABLE\033[0m   %s -> %s\n' "${direction}" "${endpoint}"
    return 0
  fi
  printf '  \033[1;33mUNREACHABLE\033[0m %s -> %s\n' "${direction}" "${endpoint}"
  return 1
}

log "target -> source mon_host endpoints"
for ep in ${SOURCE_ENDPOINTS}; do
  host="${ep%:*}"
  port="${ep##*:}"
  if run_check "target -> source mon" "${ep}" target_check "${host}" "${port}"; then
    reachable=$((reachable + 1))
  else
    failures=$((failures + 1))
  fi
  sleep 1
done

log "source -> target arbiter Service"
for port in ${SOURCE_TARGET_PORTS}; do
  if run_check "source -> target arbiter" "${TARGET_IP}:${port}" source_check "${TARGET_IP}" "${port}"; then
    reachable=$((reachable + 1))
  else
    failures=$((failures + 1))
  fi
done

total=$((reachable + failures))
[ "${total}" -gt 0 ] || die "no network checks were executed"

if [ "${NETWORK_MODE}" = "routed" ]; then
  [ "${failures}" -eq 0 ] \
    || die "routed mode: ${failures}/${total} network checks failed — cross-cluster data path is broken"
  log "PASS: all ${total} cross-cluster network checks succeeded (routed mode)"
else
  [ "${reachable}" -eq 0 ] \
    || die "none mode: ${reachable}/${total} checks unexpectedly reachable — partition is partial"
  log "PASS: all ${total} cross-cluster network checks failed as expected (none mode)"
fi