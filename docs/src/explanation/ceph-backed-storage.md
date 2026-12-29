# Ceph-Backed Storage for Databases

Kubernetes has two StorageClasses: `nfs-<cluster_name>` (the default — general file storage, backed by the NFS NAS) and `ceph-rbd-<cluster_name>` (opt-in — database and other block-semantics-sensitive workloads, backed by the existing Proxmox Ceph cluster). This page covers the Ceph one.

---

## Why a second StorageClass

NFS's fsync/locking semantics are a real, documented risk for databases — not a theoretical concern (potential data corruption on unclean shutdowns, among other issues). Keycloak's hand-rolled Postgres `StatefulSet` accepted this tradeoff early on rather than block on solving it; this closes that gap (#28).

The rule of thumb: **bulk files** (photo/video libraries, documents) are fine on NFS — sequential reads, no locking-sensitivity, and it's what the NAS's disks are for. **Databases** (Postgres, and especially SQLite — SQLite is explicit that it doesn't recommend its database file live on a network filesystem at all) want the new Ceph-backed class instead. A single app can use both: e.g. Immich's Postgres on `ceph-rbd-<cluster_name>`, its photo library on `nfs-<cluster_name>`.

## What "Ceph pool" means here

No new hardware, no new Ceph cluster. The 3 Proxmox nodes already run Ceph (the `ceph-1` datastore) as hyperconverged storage for Talos VM disks — a Ceph **pool** is a logical namespace *within* that existing cluster, not a physical thing, so this is the same disks and same cluster, just a second logical bucket alongside the one VM disks already live in. An empty pool costs nothing until real data is written to it.

The pool is dedicated (`k8s-<cluster_name>-rbd`), not shared with the pool VM disks use, specifically so Kubernetes' Ceph credential can be scoped to touch *only* this pool — a bug or compromise on the Kubernetes storage side then structurally can't reach VM disk storage, even in the worst case.

## How it's wired

- **The pool itself is Tofu-managed**: `proxmox_ceph_pool.k8s_rbd` in the `talos-cluster` unit (`tofu/modules/talos-cluster/main.tf`) — `application = "rbd"`, `size = 3`/`min_size = 2` (standard 3-way replication), `add_storages = false` (not also registered as a generic Proxmox VM-disk storage target).
- **ceph-csi (RBD), external-cluster mode** — connects directly to the existing Ceph cluster; no Ceph daemons run inside Kubernetes. Deployed in `core-addons` (`tofu/modules/core-addons/main.tf`, `helm_release.ceph_csi_rbd`), parallel to `csi-driver-nfs`. Not the default StorageClass — NFS stays default, apps opt into `ceph-rbd-<cluster_name>` per-PVC.
- **`env.hcl`'s `ceph` block** (`pool_name`, `cluster_id`, `monitors`) holds the facts about the shared physical cluster — the fsid/monitor addresses are the same regardless of environment (same 3 physical nodes), only the pool name is environment-scoped so environments don't collide on the same physical cluster.

**CephX credentials** (Ceph's own internal auth, separate from Proxmox's PVE user management) can't be Tofu-managed — see the [Deploy From Scratch](../guides/deploy-from-scratch.md) guide's prerequisites for the required manual bootstrap step, and [Stand Up a New Environment](../guides/stand-up-a-new-environment.md) for repeating it on a new environment. `ceph_rbd_client_key` in `secrets.enc.yaml` is keyed **per environment** (`{prod: ..., <other-env>: ...}`), not a single flat value — each environment gets its own CephX auth entity scoped to its own pool, and a shared single key silently breaks whichever environment doesn't currently own the stored value (found live the first time two environments coexisted: `ceph-csi`'s connection failed `rados: ret=-13, Permission denied` rather than the Tofu apply itself hard-failing). If `ceph-csi`'s provisioner already attempted and failed a connection before the correct key was in place, it can cache that failure — `kubectl rollout restart deployment -n ceph-csi-rbd ceph-csi-rbd-provisioner` forces it to reconnect with the current Secret.

## The VMs are x86-64-v3

cephcsi 3.18 and later images are built on Rocky Linux 10, whose glibc needs an x86-64-v3 CPU (AVX2, BMI2, FMA). The Talos VMs used the Proxmox CPU type `x86-64-v2-AES`, so the first `core-addons` apply with chart 3.18.2 failed: the new containers died at start with `Fatal glibc error: CPU does not support x86-64-v3`, the Helm upgrade timed out (`context deadline exceeded`), and the release was rolled back to 3.17.1. All six VMs now run `x86-64-v3` (`node_resources.cpu_type` in `env.hcl`, changed one VM at a time as in [Resize Cluster Nodes](../guides/resize-cluster-nodes.md)), and the 3.18.2 image starts on them. The hosts are i9-12900H, which have no AVX-512, so an image that needs x86-64-v4 still cannot run here. The Helm chart is removed in ceph-csi 3.19 in favor of the Ceph-CSI operator, so 3.18.x is the last line this chart can follow.

## RBD stalls are tolerated, not fixed

The workers' kernel RBD devices stall for minutes at a time: I/O is submitted and nothing completes, on every Ceph-backed volume of a node at once (issue #165). Over 8 days of node-exporter data there were 57 episodes, about 7 a day, mostly on k8s-node-02. Durations are not a smooth spread: 35 of 57 lasted 4.5 to 6 minutes, 13 lasted 10 minutes or more, 3 lasted 15 or more, and the longest was 24. Ceph reports `HEALTH_OK` with 1 to 5 ms OSD commit latency at rest. The operator's assessment is that latency spikes under load on the disks beneath the hyperconverged Ceph hosts, which this repo cannot fix, so workloads are sized to ride it out instead. None were seen in the 13 hours after the 2026-12-18 Talos 1.14 and kernel 6.18 upgrade, which is too short to call it fixed.

The rule for anything with a Ceph-backed volume: a liveness probe must tolerate at least 30 minutes of the process being unresponsive, or not exist. A restart cannot unwedge the volume, and a start during a stall can crash on opening its database. Over those 8 days, 12 of Garage's 13 restarts and all 4 of Prowlarr's fell inside stall windows; no other workload's restarts correlated.

## Verification

```bash
kubectl get storageclass ceph-rbd-prod
kubectl get pods -n ceph-csi-rbd
```

A real bound PVC that a pod can actually write to and read back from (not just a `StorageClass` object existing, and not just "the PVC bound" — a fresh RBD volume can still reject writes on a `fsGroup` mismatch, see [Migrate Storage to Ceph](../guides/migrate-storage-to-ceph.md)) confirms the whole chain — Ceph pool, CephX auth, ceph-csi, NetworkPolicy egress to the monitors — actually works end-to-end.
