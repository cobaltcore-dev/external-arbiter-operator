<!--
# SPDX-FileCopyrightText: Copyright 2025 SAP SE or an SAP affiliate company and cobaltcore-dev contributors
#
# SPDX-License-Identifier: Apache-2.0
-->
# Quorum-survival e2e harness

This harness proves the operator's core control-plane property: **after a source
Ceph monitor is lost, quorum survives because the external arbiter monitor is a
voting member.**

The suite covers baseline quorum membership, source monitor failure injection,
post-failure quorum assertions, and a negative control that verifies quorum is
lost when two source monitors are unavailable.

> **Topology:** both the source cluster and the external arbiter run in one k3d
> cluster, in separate namespaces. This verifies quorum behaviour, but it does
> **not** verify cross-cluster networking, routing, DNS, or firewall behaviour.

## Run

```bash
bash test/e2e/quorum/run.sh
```

Run the negative control separately:

```bash
NEGATIVE_CONTROL=1 bash test/e2e/quorum/run.sh
```

Useful options:

```bash
KEEP_CLUSTER=1 bash test/e2e/quorum/run.sh  # leave k3d up for debugging
bash test/e2e/quorum/99-teardown.sh         # delete the k3d cluster
```

The harness needs `docker`, `k3d`, `kubectl` (>= 1.23), `jq`, and `helm`.
Allow roughly **16 GB RAM** and **12 minutes** for a cold run.

## What each step does

| Step | Purpose |
|---|---|
| `00-k3d-up` | Create a k3d cluster with one server and two agents |
| `10-rook-install` | Install cert-manager and the Rook operator |
| `15-osd-loopdev` | Attach a loop-backed block device on every node |
| `20-cephcluster` | Create the source `CephCluster` with `mon.count=3` and wait for Ready |
| `30-operator-deploy` | Build/import the operator image and install its Helm chart |
| `40-remote-kubeconfig` | Create target RBAC and the remote kubeconfig Secret |
| `50-apply-arbiter` | Apply `RemoteCluster` and `RemoteArbiter`; wait for Ready |
| `60-assert-baseline` | Assert four mons are in quorum and an `ext-*` arbiter is voting |
| `70-kill-mon` | Scale one source mon Deployment to zero and record its mon ID |
| `80-assert-survival` | Assert the victim is absent, exactly three mons remain, and the arbiter still votes |
| `99-teardown` | Delete the k3d cluster unless `KEEP_CLUSTER=1` |

## Positive and negative controls

The default run kills one of the three source mons. The expected result is a
three-member quorum consisting of two source mons and the external arbiter.

`NEGATIVE_CONTROL=1` scales down a second source mon. Only two of the original
four mons then remain, which is below majority. Step 80 inverts its assertion
and passes only when quorum is lost.

Run both modes for the full proof. A positive result alone does not show that
the arbiter's vote is load-bearing.

## Namespaces

- `rook-ceph` — source Rook Ceph mons, mgr, OSDs, and toolbox.
- `arbiter-operator` — operator, custom resources, and remote kubeconfig Secret.
- `external-arbiter` — target namespace for the external arbiter mon.

## Caveats

- Re-running against a `KEEP_CLUSTER=1` cluster is not idempotent: the victim
  mon remains scaled to zero and loop-backed OSD state persists. Start from a
  fresh cluster or run `99-teardown.sh` first.
- When running steps individually, `$VICTIM_FILE`
  (`${TMPDIR:-/tmp}/arbiter-e2e-victims`) connects steps 70 and 80. Clear it
  between unrelated manual runs.
- This harness deliberately removes the cross-cluster networking footprint. A
  separate two-cluster test is still required before releasing monitor capacity
  based on the external-arbiter design.