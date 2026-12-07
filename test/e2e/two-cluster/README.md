<!--
# SPDX-FileCopyrightText: Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
#
# SPDX-License-Identifier: Apache-2.0
-->
# Two-cluster network-path e2e harness

This harness proves the external arbiter works across a real cluster boundary:
**bidirectional cross-cluster Ceph monitor reachability, and an `ext-*` monitor
that is actually present in the source cluster's `quorum_names` and voting.**
A `RemoteArbiter` reporting `Ready` is not accepted as proof of either property.

It uses two k3d clusters on a shared Docker network, programs routed service
networking between them, and reuses the quorum harness's source-cluster setup
and failure assertions unchanged.

> **Execution status:** this harness could not be executed in the authoring
> environment because Docker and k3d were unavailable. Only `bash -n` and
> static checks were run; no runtime pass is claimed.

## What this proves

- The target-side arbiter can open TCP connections to every copied source
  `mon_host` endpoint, which is the bootstrap/join path (`MMonJoin`).
- Source monitors can open TCP connections to the arbiter's advertised target
  Service `ClusterIP:3300`, which is the ongoing quorum path.
- Before failure injection, source `quorum_status` contains exactly four voters,
  including at least one `ext-*` monitor.
- After one source monitor is killed, exactly three voters remain, the recorded
  victim is absent, and `ext-*` is still voting.
- With `NEGATIVE_CONTROL=1`, losing a second source monitor loses quorum, so the
  survival assertion is not vacuous.
- With `NETWORK_MODE=none`, the same checks become a partition test: no data-plane
  probe may succeed and `ext-*` must not vote, even if control-plane objects look
  healthy.

## Topology

Both clusters attach to the shared Docker network `arbiter-two-cluster-net`
(`172.30.0.0/16` by default).

| Property | Source cluster | Target cluster |
|---|---|---|
| k3d cluster / context | `arbiter-source` / `k3d-arbiter-source` | `arbiter-target` / `k3d-arbiter-target` |
| Nodes | 1 server + 2 agents | 1 server |
| Pod CIDR | `10.42.0.0/16` | `10.44.0.0/16` |
| Service CIDR | `10.43.0.0/16` | `10.45.0.0/16` |
| Cluster DNS | `10.43.0.10` | `10.45.0.10` |
| Kubernetes API on host | `127.0.0.1:16443` | `127.0.0.1:16444` |
| Main namespaces | `rook-ceph`, `arbiter-operator` | `external-arbiter` |
| Workload | Rook Ceph mons/OSDs, toolbox, operator, `RemoteCluster`/`RemoteArbiter` | External arbiter mon |

```text
                 shared Docker network 172.30.0.0/16

   SOURCE k3d                                  TARGET k3d
   1 server + 2 agents                         1 server
   pods     10.42.0.0/16                       pods     10.44.0.0/16
   services 10.43.0.0/16                       services 10.45.0.0/16
   API      127.0.0.1:16443                    API      127.0.0.1:16444

   every source node:                          target server:
     10.45.0.0/16 via <target-server-IP>         10.43.0.0/16 via <source-server-IP>
```

## Routed service networking

`00-k3d-up.sh` discovers the source and target server Docker IPs on the shared
network, then programs the routes with `ip route replace`:

- **Every source node** routes the target service CIDR (`10.45.0.0/16`) via the
  **target server Docker IP**.
- The **target server** routes the source service CIDR (`10.43.0.0/16`) via the
  **source server Docker IP**.

The remote kubeconfig created by `40-remote-kubeconfig.sh` points at the target
server node's Docker IP on port `6443`
(`https://<target-server-docker-ip>:6443`), not at the host-mapped API port.
The source operator pod therefore reaches the target API over the shared Docker
network.

This emulates **routed service networking (Globalnet-style L3)**: service
ClusterIPs are globally meaningful because the harness supplies the missing
inter-cluster routes. It deliberately does **not** deploy or test production
Multicluster Services (MCS) or Submariner, and it does **not** prove production
firewall configuration.

The routes are ordinary container routes, so they are ephemeral. `00-k3d-up.sh`
re-applies them in `routed` mode and removes them in `none` mode; rerun `00`
after recreating either cluster.

## The two independent data-plane directions

A green run must test both directions. `RemoteArbiter Ready` only says the
source operator could reach the target Kubernetes API and reconcile objects.

| Direction | Consumer and purpose | What `55-network-check.sh` does |
|---|---|---|
| Target arbiter → source monitors | The arbiter's copied source `mon_host` endpoints; bootstrap and `MMonJoin` | Reads `ROOK_CEPH_MON_HOST` from a source mon Deployment (including its Secret reference), normalizes msgr2/msgr1 `IP:port` endpoints, and probes each one from the target arbiter pod, or a temporary busybox pod if no arbiter pod is running |
| Source monitors → target arbiter | The arbiter's advertised target Service `ClusterIP:3300`; ongoing quorum traffic | Reads the target arbiter Service ClusterIP, verifies the Deployment's `--public-addr` equals that ClusterIP, and probes `ClusterIP:3300` from the source toolbox; port `6789` is also checked if the Service exposes it |

In `routed` mode every probe must succeed. In `none` mode every probe must fail;
partial reachability is a failure, because it would mean the partition is not
real.

## Prerequisites

- `docker` with a reachable daemon
- `k3d`
- `kubectl` >= 1.23 (`kubectl wait --for=jsonpath=` is used by reused steps)
- `jq`
- `helm`
- `base64` and standard shell userland; k3d node images must provide `ip`
  (iproute2), which `00-k3d-up.sh` checks

Allow roughly **16 GB RAM** and **12+ minutes** for a cold run.

## Run

Full routed proof:

```bash
bash test/e2e/two-cluster/run.sh
```

Negative quorum control (kills two source mons; expects quorum loss):

```bash
NEGATIVE_CONTROL=1 bash test/e2e/two-cluster/run.sh
```

Partition/falsification case (no service routes; expects no cross-cluster
reachability and no `ext-*` vote):

```bash
NETWORK_MODE=none bash test/e2e/two-cluster/run.sh
```

Leave both clusters and the Docker network running for debugging:

```bash
KEEP_CLUSTER=1 bash test/e2e/two-cluster/run.sh
```

Tear down manually:

```bash
bash test/e2e/two-cluster/99-teardown.sh
```

`run.sh` switches the ambient kubectl context to the source cluster, invokes the
reused quorum steps with the environment they expect, and runs teardown on exit
unless `KEEP_CLUSTER=1`. `99-teardown.sh` deletes both k3d clusters, removes the
Docker network only if this harness created it, and clears the victim/state
files. `KEEP_CLUSTER=1 bash test/e2e/two-cluster/99-teardown.sh` leaves everything
running.

Run the positive mode and both falsification modes (`NEGATIVE_CONTROL=1` and
`NETWORK_MODE=none`) for the full proof.

## Files and step order

`run.sh` executes:

```text
00 → 10 → 15 → 20 → 30 → 40 → 50 → 55
                                  ├─ none:  65 → PASS
                                  └─ routed: 60-wait → 60 → 70 → 80 → PASS
```

| File | Origin | Purpose |
|---|---|---|
| `lib.sh` | two-cluster | Shared topology configuration, context-bound `kubectl` wrappers, Docker/IP/route helpers, Ceph quorum readers, and network probes. No side effects when sourced. |
| `00-k3d-up.sh` | two-cluster | Create or reuse the shared Docker network and both k3d clusters, wait for nodes, verify the API Service ClusterIPs match the configured service CIDRs, and program (`routed`) or remove (`none`) service routes. |
| `10-rook-install.sh` | `../quorum`, unchanged | Install cert-manager and the Rook operator on the source cluster; disable unused CSI components. |
| `15-osd-loopdev.sh` | `../quorum`, unchanged | Attach a loop-backed block device on every source node before Ceph starts. |
| `20-cephcluster.sh` | `../quorum`, unchanged | Create the source `CephCluster` with `mon.count=3` and wait for Ready and three mons. |
| `30-operator-deploy.sh` | `../quorum`, unchanged | Build/import the operator image and install the operator Helm chart. |
| `40-remote-kubeconfig.sh` | two-cluster | Create the target namespace and arbiter-installer RBAC, mint a target ServiceAccount token, and store a kubeconfig Secret in the source operator namespace. The kubeconfig uses the target node IP on port `6443`. |
| `50-apply-arbiter.sh` | two-cluster | Apply the `RemoteCluster` and `RemoteArbiter`; in `routed` mode gate on `RemoteArbiter Ready` and target Deployment availability, while in `none` mode only observe and record those control-plane signals. |
| `55-network-check.sh` | two-cluster | Decisive bidirectional data-plane gate: target → copied source `mon_host` endpoints and source → target arbiter Service ClusterIP. |
| `60-wait-for-quorum.sh` | two-cluster | Poll source `quorum_status` until four voters including `ext-*` are present (default 600 s), compensating for the arbiter's asynchronous join. |
| `60-assert-baseline.sh` | `../quorum`, unchanged | One-shot assertion that source quorum has exactly four voters and at least one `ext-*` voter. |
| `65-assert-partitioned.sh` | two-cluster | `NETWORK_MODE=none` only: after a settle period, assert exactly three source voters and zero `ext-*` voters; log control-plane health as a non-authoritative false-positive signal. |
| `70-kill-mon.sh` | `../quorum`, unchanged | Scale one source mon Deployment to zero and record its Ceph mon ID; with `NEGATIVE_CONTROL=1`, scale down a second source mon too. |
| `80-assert-survival.sh` | `../quorum`, unchanged | Default: every recorded victim is absent, exactly three voters remain, and `ext-*` still votes. Negative control: pass only when quorum is lost. |
| `99-teardown.sh` | two-cluster | Delete both k3d clusters and harness-owned state; remove the Docker network only if `00` created it. Honors `KEEP_CLUSTER=1`. |
| `run.sh` | two-cluster | Orchestrate all steps, select the source context, pass `CLUSTER`, `NEGATIVE_CONTROL`, `KILL_SETTLE`, `VICTIM_FILE`, and `NETWORK_MODE` to reused steps, and trap teardown. |
| `manifests/remote-cluster.yaml` | two-cluster | Source-side `RemoteCluster` in `arbiter-operator`, referencing the remote kubeconfig Secret and target namespace `external-arbiter`. |
| `manifests/remote-arbiter.yaml` | two-cluster | Source-side `RemoteArbiter` using `monIdPrefix: "ext-"` and an explicitly configured `ClusterIP` Service. |

## Positive proof and negative controls

### Positive: one source mon lost, arbiter keeps quorum

1. **Baseline:** `60-wait-for-quorum.sh` waits for the asynchronous join, then
   `60-assert-baseline.sh` requires exactly **4 voters including `ext-*`** in
   source `quorum_names`.
2. **Failure:** `70-kill-mon.sh` scales one source mon Deployment to zero and
   records the victim.
3. **Survival:** `80-assert-survival.sh` requires **exactly 3 voters**, the
   recorded victim absent, and `ext-*` still voting. The expected membership is
   two source mons plus the external arbiter.

### `NEGATIVE_CONTROL=1`: quorum must be load-bearing on the arbiter

`70-kill-mon.sh` scales down a second source mon, leaving only two of the
original four voters, below majority. `80-assert-survival.sh` inverts its
assertion and passes only when quorum is lost: the toolbox must first be
reachable, then Ceph must time out, report lost quorum, or show fewer than three
voters.

### `NETWORK_MODE=none`: partition falsification

This is a separate falsification case, not a variation of the mon-kill control:

- `00` removes both service-CIDR routes.
- `55` requires **all** cross-cluster probes to fail.
- `50` may still observe `RemoteArbiter Ready` and an available target
  Deployment, because the target API remains reachable over the Docker network.
  Those objects are recorded but are not accepted as voting proof.
- `65` requires source quorum to remain at exactly its **3 source voters**, with
  **no `ext-*` voter**, even if the control plane looks healthy.

## Caveats

- **Start from fresh clusters for each run.** Re-running against a
  `KEEP_CLUSTER=1` cluster is not idempotent: the victim mon remains scaled to
  zero, loop-backed OSD state persists, and prior state files remain. Run
  `99-teardown.sh` first.
- **`VICTIM_FILE` links steps 70 and 80.** It defaults to
  `${TMPDIR:-/tmp}/arbiter-two-cluster-e2e-victims`. When running steps
  individually, keep it consistent and clear it between unrelated manual runs.
  `STATE_DIR` defaults to `${TMPDIR:-/tmp}/arbiter-two-cluster-e2e` and records
  network ownership plus observed arbiter state.
- **The baseline assertion is one-shot.** `60-assert-baseline.sh` is reused
  unchanged; `60-wait-for-quorum.sh` wraps the wait for the asynchronous
  `ext-*` join in a bounded retry loop before the one-shot assertion runs.
- **Routes are ephemeral.** They live inside k3d node containers and are
  re-applied by `00-k3d-up.sh`; they are not persistent host or production
  network configuration.
- **The default `ClusterIP` Service type is intentional.** The
  `RemoteArbiter` manifest sets `spec.service.type: ClusterIP` explicitly. This
  harness supplies the missing L3 route to that stable target ClusterIP.
  `hostNetwork` is not used.
- **Network scope is limited.** Routed service CIDRs emulate Globalnet-style L3
  connectivity only; this is not an MCS/Submariner test and not evidence of a
  production firewall configuration.
- **No claim of production readiness is made.** The harness was authored
  without Docker/k3d available and received static checks only, not a runtime
  validation.

## Namespaces

- `rook-ceph` (source) — source Ceph mons, mgr, OSDs, and toolbox.
- `arbiter-operator` (source) — operator, `RemoteCluster`, `RemoteArbiter`, and
  the remote kubeconfig Secret.
- `external-arbiter` (target) — external arbiter mon Service, Deployment, and
  temporary network-check pod when needed.