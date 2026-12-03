# Storage Migration: openebs-hostpath → Ceph

## Tiering matrix

| Workload | Target StorageClass | Rationale |
|---|---|---|
| media xarr configs (bazarr/dispatcharr/lidarr/prowlarr/radarr/readarr/sonarr, plex, tautulli, tdarr, hydra, seerr, sabnzbd, recyclarr) | `ceph-block-economy` | bulk, read-mostly, compression-friendly |
| monitoring (loki/tempo chunks, thanos store) | `ceph-block-economy` | size-first, lz4 offset HDD I/O |
| CNPG DBs (all Postgres clusters) | `ceph-block-ssd` | latency-sensitive, small; migrated 2026-10-08, see "CNPG Postgres → ceph-block-ssd" |
| elastic | `ceph-block` | search I/O; nvme-tier SCs unused in early migration |
| redpanda | `ceph-block` | kafka-style block storage on replica-3 |
| kubevirt VM disks + volsync pairs | `ceph-block` | small, latency-sensitive |
| media bulk assets (plex library, tdarr cache) — later | `ceph-block-economy` (HDD, replica 2) | large sequential, compression |

Pools backing these tiers:
- `ceph-blockpool` — replica 2, host-domain failure, span class (any); dropped from replica 3 on 2026-11-25, see `docs/ceph-hygiene-runbook.md` section 14.
- `ceph-blockpool-ssd` — **replica 1** on the `ssd` CRUSH class (`osd.3` melusine, `osd.8` unraid-worker, `osd.9`/`osd.10` noxx). The noxx OSDs (2x480GB SATA SSD, MegaRAID JBOD, added 2026-12-03) lifted the pool's max available from ~500GiB to ~1.7TiB; replica 1 remains deliberate for now. History in `docs/ceph-hygiene-runbook.md` sections 5 and 14.
- `ceph-blockpool-nvme` — **replica 1** on the `nvme` CRUSH class (`osd.4`-`osd.7`, the 250GB WD Blue SN570 NVMe drives of `work-00..03`). All four OSDs live on one Proxmox host, so it is not HA against PVE host loss. History in `docs/ceph-hygiene-runbook.md` sections 10 and 14.
- `ceph-blockpool-economy` — replica 2, failureDomain `osd`, `hdd` class (melusine's 4 HDDs, ~10 TiB)

## CRUSH device classes (as provisioned)

- work-00..03 OSDs (250GB NVMe passed through as virtio-scsi): `nvme`
- melusine OSDs: osd.0-2 `hdd` (bare-metal HDD pass-through), osd.3 `ssd` (SATA SSD)
- unraid-worker OSD (osd.8): `ssd`
- noxx OSDs: osd.9/osd.10 `ssd` (2x480GB SATA SSD behind the MegaRAID 2208, converted to JBOD 2026-12-03)

`docs/ceph-hygiene-runbook.md` sections 5 and 10 are authoritative for device classes and the pool re-home history.

If an OSD shows the wrong class:
`ceph osd crush rm-device-class osd.N; ceph osd crush set-device-class ssd osd.N`

## VolumeSnapshotClasses

- `ceph-block-snapshot` (Retain, default)
- `ceph-block-snapshot-delete` (Delete)

## One whatever migration procedure (VolSync rsync pattern)

Per-PVC, HostPath → Ceph offline copy:
1. Scale the workload to zero (`kubectl scale deploy --replicas=0` or cnpg hibernation)
2. `ReplicationSource` on the openebs PVC (rsync copyMethod Direct), one-shot trigger
3. `ReplicationDestination` with `destinationPVC: <same-name>`, `storageClassName: ceph-block-economy`
4. Scale back up; delete the old PV manually (Retain polarity opposite) when the workload is green
5. Commit the ns/app cutover in this repo; remove the volsync migration pair

Reference implementation (will live in the repo as `*/migration/replication*.yaml`) — the
influxdb backup dir (`kubernetes/infra/monitoring/influxdb/backup/`) is today's volsync style guide.

## Status 2026-09-15 (handoff)

### Done + verified live
- Rook-Ceph enabled & healthy: 8 OSDs, 3 mon, 2 mgr, 2 rgw, 13 pools, 11TiB avail, HEALTH_OK
  - work-00..03 (QEMU-passed disks) → deviceClass hdd (reclassified; see `docs/ceph-hygiene-runbook.md` section 5)
  - melusine (bare-metal HDD passthrough) → 4 OSDs, deviceClass hdd (~10TiB)
  - economy pool: replica2, failureDomain osd, hdd class; crush rule ceph-blockpool-economy exists
- melusine main.tf trimmed to disk0 only; talos config re-applied with disks-patch
- Dead per-disk SCs (openebs-bulk-hdd-3t/-4t/-4t-b, openebs-ssd-480) removed from repo — 0 PVs used them
- Pilot validated on ceph-block-economy: PVC Bound, 32MiB write + md5 read
- infra fix during setup: kyverno require-pod-resources excludes rook-ceph
- Runbook files: `docs/storage-migration.md`; VolSync reference pattern (`influxdb/backup/`)

### NOT yet migrated (cutover batches OPEN)
- 50 PVCs still on openebs-hostpath (68 on csi-nfs; those are out of scope):
  media **36** (blocked: `kubernetes/apps/media/**` is gone from main; flux runs
  those apps from stale artifact revisions — resolve media-tree source of truth first)
  monitoring 7 — loki/tempo/kube-prom-stack/...; influxdb sts already scaled to 0
  (good first candidate: no downtime for users)
  elastic 3 / redpanda 3 / vms 3

### Operational temp setbacks (verify before assuming permanent)
- replicas lowered during the collapse-cascade: loki-chunks-cache(1),
  loki/tempo-ingester(-1 ea), istiod(1) — rebalance after DB migration lands
- node labels added by hand: work-00..03 `node-role.kubernetes.io/worker=""`
  (RGW placement needs it; put it in the melusine machineconfig / tofu labels)
- `ceph config set global mon_data_avail_warn 15` (was flapping at work-02's /var
  free space, now 69%+)
- work-01 carries `rook.enable-hostworks=true` label used only for the operator
  placement pin — removable once operator placement relies on FCNS only

### Cleanup at the end of the whole project
- disable localpv-provisioner in openebs helmrelease; delete remaining
  `/var/openebs/local` kubelet mount patch; then fully erase disk0 once the last
  PV is off it — this namespace only

## Blocking incident 2026-09-15 (mass migration暂停)

- influxdb is the pilot but its openebs PV is pinned to unraid-worker: kubelet
  rejects/evicts new pods on that node under DiskPressure — ribbon same for
  ctrl-01 (thanos-store, kube-apiserver listed in eviction set). Two nodes are
  currently disk-pressure tainted.
- Lifting the mass-migration outage requires at the Proxmox boundary:
  - Check ephemeral partition size on ctrl-01 (sda5) and unraid-worker (vda6)
  - wipefs the txh; delete the huge ephemeral Volume data and reshape at VM
    level; this means changing the tofu block
- Once nodes have disk headroom, un-taint (`kubectl taint node
  kubernetes.io/disk-pressure` is self-correcting by kubelet), then resume:
  1) influxdb copy per migration-pair.yaml
  2) batch of monitoring
  3) media (locate source of truth first, currently stale artifacts)
  4) elastic/redpanda/vms
- Also confirmed live during migration-pair changes: csi-rbd nodeplugin needed
  explicit tolerations patch (patched live; must be committed in the rook
  helmrelease `csi.` values — patch `tolerations` per the reference examples
  already in csi-operator-rbac.yaml)

## Pilot-thread update 2026-09-15b

- ctrl-01 auto-untainted briefly but re-entered DiskPressure (ephemeral-storage
  is the constrained resource). `kube-dispatcher kubectl describe node`
  confirms DiskPressure True. Copy job was evicted 3 times.
- unraid-worker still under the same pressure even after cleanup; influxdb's
  source PVC remains pinned there — leaves runbook blocked.
- Runbook is accurate for the *next* session's pilot: **prometheus-db0**
  (1Gi, openebs-hostpath on ctrl-01) is a smaller workload than influxdb; the
  pilot script (prom-db-copy) is named and resumable as configured here.
- IMPORTANT: copy jobs fired 3 times failed with DiskPressure until Proxmox
  expands ephemeral data volume — block remains until then.

## CLOSING HANDOFF (2026-09-15)

Status: infrastructure migration DONE (13 commits verified live).
Remaining work is precisely gated on TWO answers from the cluster operator:

### Action ①   — Proxmox expansion (unblocks 5b + 6b)
- Expand /var ephemeral on work-01, ctrl-01, unraid-worker VMs.
- After the resize completes and kubelet untaints (`kubectl get nodes` shows no
  `node.kubernetes.io/disk-pressure` taint), run this pilot:
  `kubectl apply -f kubernetes/infra/monitoring/influxdb/migration/migration-pair.yaml`
  (prometheus-db0 pilot is the alternative; both are documented in this file)
  Then proceed with monitoring → CNPG (kubectl cnpg backup) → media → elastic
  → redpanda → vms, one app at a time, verification checked per run.

### Action ②   — locate media manifests
- `kubernetes/apps/media/**` is no longer in main. 15 flux kustomizations
  reference deleted paths. Options:
  a) Re-add tree from git history (if found in old refs)
  b) Provide the chosen manifest repo/path, I'll copy it into place, verify
     all 36 media PVCs, then resume cutovers

### Ceph live-state (for cross-checking on next session)
```
kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.ceph.health}'
# expected: HEALTH_OK
kubectl get sc | grep ceph
# expected: 8 ceph-* classes all functional
```

### Git pointers
- 13 commits pushed this session, latest `1be7647d2`
- volsync pair: kubernetes/infra/monitoring/influxdb/migration/migration-pair.yaml
- CSI tolerations (live-verified): kubernetes/operators/rook-ceph/cluster/app/csi-driver.yaml

## CNPG Postgres → ceph-block-ssd (2026-10-08)

All CNPG Postgres clusters were moved from `ceph-block` to `ceph-block-ssd`
(`ceph-blockpool-ssd`, replica 2 across osd.3+osd.8). `gravitino-db` (the
Gravitino replacement for lakekeeper) sits on `ceph-nvme-block`. Method,
verified per cluster:

- 3-instance clusters (atuin-db, tandoor-db, harbor-db, kellnr-db): rolling PVC
  replacement — for each replica delete `pvc/<inst>` + `pod/<inst>`; the
  operator re-creates the PVC on the new class and rejoins via `pg_basebackup`;
  then `kubectl cnpg promote` a new-class replica; then rebuild the old primary
  last. This also rebuilt the previously stuck replicas (harbor-db-1
  crashloop, kellnr-db-1 recovery stall).
- Single-instance clusters (postgres-db, authentik-db): commit `instances: 2`,
  wait for the join with zero replay gap, fail over (delete the primary pod —
  CNPG v1.30 planned switchover aborts with `Wrong target primary` on these),
  then commit `instances: 1` and remove the old instance.
- `immich-db`: rebuilt from scratch (fresh cluster on `ceph-block-ssd` +
  `pg_dumpall` restore) after its storage was lost. Its database held no user
  data (only immich's geodata reference tables, restored exactly), so nothing
  was lost.
- Out of scope: `postgis-db` (ks commented out, live but unmanaged), the
  `media` namespace *arr DBs (not in main), and `gravitino-db` (other session).

Gotchas worth remembering for the next storage move:

- PVs created before commit `90136f526` carry `unmapOptions: krbd:rxbounce` in
  `spec.csi.volumeAttributes`; `rbd unmap` fails with
  `unknown unmap option 'rxbounce'` and node unstage wedges. `spec` is
  immutable after creation, so old volumes must be unmapped by hand on their
  node via the CSI node plugin
  (`kubectl -n rook-ceph exec <nodeplugin> -c csi-rbdplugin -- rbd unmap ceph-blockpool/<csi-vol>`),
  otherwise PVC/PV deletion stalls.
- The attach/detach controller can wedge on volumes whose `VolumeAttachment`
  is force-deleted: if a pod reports Multi-Attach but no VA exists, create the
  expected VA manually — its name is deterministic per volume+node and the
  kubelet error message names it.
- After each instance rebuild, stale `VolumeAttachment` + `PersistentVolume`
  objects may need manual cleanup (delete VA, then PV; verify the RBD image is
  gone with `rbd ls ceph-blockpool`).
- `kellnr-db` gained a `ScheduledBackup` (it previously only had WAL
  archiving, with no base backup).
