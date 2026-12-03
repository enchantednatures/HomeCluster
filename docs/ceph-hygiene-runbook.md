# Ceph Health Hygiene Runbook

## 1. Scope and accepted end state

This runbook is the durable operational record for the Ceph health hygiene pass on the HomeCluster cluster. It explains why the cluster runs at `HEALTH_WARN` by design, how to reproduce and verify the accepted end state, and how to roll the device-class changes back.

Cluster baseline: Rook `v1.20.7`, Ceph `20.2.4` (Tentacle), Talos `v1.13.9` with kernel `6.18.44-talos` on all seven nodes. Last verified: 2026-09-26.

> **2026-12-03 update:** `ceph-blockpool-economy` has been retired. Its volumes
> were copied into `ceph-blockpool`, which is now the single HDD tier:
> `failureDomain: osd`, `deviceClass: hdd`, size/min_size 2, CRUSH rule
> `ceph-blockpool-hdd-osd`. The `ceph-block-economy` StorageClass remains only
> as a legacy alias for the few PVCs that predate the merge; new workloads use
> `ceph-block`. The `rook` mgr module is also enabled again, so `ceph orch` and
> the dashboard orchestrator pages work (Ceph 20.2.5 guards the prometheus
> module against the old `node_proxy_fullreport` crash). Treat older economy
> pool references below as historical.

The accepted end state is a single `HEALTH_WARN` with exactly these codes:

| Code | State | Reason |
|---|---|---|
| `AUTH_INSECURE_CLIENT_KEY_TYPE` | present, unmuted, count 4 | Kernel-gated, see section 2 |
| `AUTH_INSECURE_KEYS_ALLOWED` | present, muted | Mute is display-only; Rook-level mute in `ceph-cluster.yaml` |
| `AUTH_INSECURE_KEYS_CREATABLE` | present, muted | Mute is display-only; Rook-level mute in `ceph-cluster.yaml` |
| `BLUESTORE_SLOW_OP_ALERT` | present, unmuted (osd.8) | Accepted residual, T7 returned NO-GO, see section 7 |

`RECENT_MGR_MODULE_CRASH` must be absent. It was the main target of this pass and is cleared by crash archiving, see section 3.

The classic transient `SLOW_OPS` check is tolerated. It names melusine HDD OSDs (`osd.1`, `osd.2`) during host-latency flaps. It is not a stable code in `ceph health --format=json` on this cluster, but the verification Job treats it as accepted so a transient flap cannot fail an otherwise-correct end state.

The plan's original "exactly 3 warnings" target was amended to include the accepted `BLUESTORE_SLOW_OP_ALERT` residual, because Task 7 returned NO-GO for the slow-op OSD (section 7).

## 2. Kernel-gated AUTH_INSECURE warnings

### What the warning says

`AUTH_INSECURE_CLIENT_KEY_TYPE` reports four auth client entities that still hold a legacy `aes` cephx key:

```
entity client.csi-cephfs-node.2 using insecure key type: aes
entity client.csi-cephfs-provisioner.2 using insecure key type: aes
entity client.csi-rbd-node.2 using insecure key type: aes
entity client.csi-rbd-provisioner.2 using insecure key type: aes
```

These are the CSI identities (`.2` = key generation 2) that Rook creates for the CephFS and RBD drivers. The count of 4 is stable and expected.

### Legacy `aes` versus secure `aes256k`

Ceph cephx supports two key types. The legacy type `aes` uses a 128-bit key. The secure type `aes256k` uses a 256-bit key. `AUTH_INSECURE_CLIENT_KEY_TYPE` exists because of CVE-2025-30156, where the weaker legacy `aes` key type is considered insecure for cephx authentication. Moving CSI entities from `aes` to `aes256k` is the fix the warning is asking for.

`msgr2` wire encryption is a separate gate and is already satisfied on this cluster (`network.connections.encryption` is configured in `ceph-cluster.yaml`). Satisfying `msgr2` does not remove `AUTH_INSECURE_CLIENT_KEY_TYPE`; that warning is purely about the on-disk cephx key type.

### Why the key type stays `aes` today

Mounting a CephFS or RBD volume whose cephx key is `aes256k` requires the **host kernel to be 7.0 or newer**. All Talos nodes currently run kernel `6.18.44-talos`, which is below 7.0. If CSI rotated to `aes256k` today, the kernel would reject the key and volume mounts would fail. This is why `spec.security.cephx.csi.keyType` stays `aes` with `keyGeneration: 2` in `kubernetes/operators/rook-ceph/cluster/app/ceph-cluster.yaml`:

```yaml
security:
  cephx:
    csi:
      keyType: aes
      keyRotationPolicy: KeyGeneration
      keyGeneration: 2
      keepPriorKeyCountMax: 1
```

The `aes256k` migration is therefore blocked on the Talos kernel, not on Ceph or Rook. This warning cannot be cleared by any manifest change while the kernel gate stands.

### What unlocks it

1. Upgrade Talos so every node runs **kernel 7.0 or newer**. Confirm with `uname -r` on each node before proceeding.
2. Set `spec.security.cephx.csi.keyType` to `aes256k` and bump `keyGeneration` (for example to `3`) to trigger rotation.
3. Rotate the CSI keys in a controlled order. Drain CSI-using workloads node by node, let the new generation land, and confirm mounts succeed before moving to the next node. Keeping `keepPriorKeyCountMax: 1` leaves the prior key valid during the rotation window.
4. Only after every CSI entity is confirmed on `aes256k` and no `aes` keys remain, consider restricting `auth_allowed_ciphers` on the monitors to disallow the legacy `aes` type.

### Why NOT to restrict `auth_allowed_ciphers` before the kernel upgrade

Restricting `auth_allowed_ciphers` (or tightening `AUTH_INSECURE_KEYS_ALLOWED` / `AUTH_INSECURE_KEYS_CREATABLE`) to disallow `aes` while the four `client.csi-*` entities still hold `aes` keys would break their authentication immediately. Every CephFS and RBD CSI mount in the cluster would fail at once, a cluster-wide storage lockout that is far worse than the warning it tries to silence. This order is load-bearing: kernel upgrade first, then `aes256k` rotation, and only then any cipher restriction. Do not reverse it.

## 3. Crash hygiene

### archive-all versus prune

`ceph crash archive-all` moves every unarchived crash into the archive. Archiving is what clears the `RECENT_MGR_MODULE_CRASH` health warning, because the warning counts unarchived crash records.

`ceph crash prune 14` is retention only. It deletes archived crash records older than 14 days. It does NOT clear `RECENT_MGR_MODULE_CRASH` on its own. Treating `prune` as the fix is the single most common mistake here.

### What runs

`kubernetes/operators/rook-ceph/cluster/app/ceph-crash-hygiene.yaml` defines both:

- One-shot `Job/rook-ceph-crash-archive-v1`: archives the backlog and then prunes. Already completed and verified; `RECENT_MGR_MODULE_CRASH` is gone and unarchived crash count is 0.
- Recurring `CronJob/rook-ceph-crash-hygiene`: schedule `17 3 * * *`, time zone UTC, `concurrencyPolicy: Forbid`. It runs `ceph crash archive-all` then `ceph crash prune 14` daily so the backlog cannot rebuild.

### EIO fallback (tracker 79357)

At very large crash backlogs, `ceph crash archive-all` can fail with `Error EIO` (tracker 79357). The Job handles this: when the command exits non-zero and its output contains `EIO`, the script runs `ceph mgr fail`, polls up to 30 seconds for a responsive mgr, and retries `ceph crash archive-all` exactly once. A non-EIO failure exits with the original status. If `EIO` persists after the retry, the Job fails and this is a real incident rather than a transient mgr issue.

### Maintenance notes

- Job names are versioned (`*-v1`) because Flux cannot mutate a completed or flux-managed Job's immutable spec in place. To re-run, add a new versioned Job (for example `rook-ceph-crash-archive-v2`) rather than editing the existing one.
- These one-shot Jobs deliberately have **no `ttlSecondsAfterFinished`**. With a TTL, Kubernetes garbage-collects the completed Job after the TTL expires, Flux then sees the resource as absent from the cluster and re-creates and re-runs it from git. For the reclass Job that is a destructive CRUSH migration, so an unintended re-run is unsafe. Keeping the completed Job object means Flux always observes it as present and `Complete`, and never re-runs it.
- To intentionally re-run a one-shot Job, delete the Job object and let Flux recreate it:
  ```bash
  kubectl -n rook-ceph delete job/<job-name>
  ```
  The reclass Job (`rook-ceph-reclass-v1`) is guarded and exits 0 without mutating anything if the migration is already applied, so re-creating it is safe.
- Rerunning archive and prune is idempotent. Both are no-ops on an empty crash list.

## 4. The `rook` mgr module is disabled

### Why

The Ceph `prometheus` mgr module calls `node_proxy_fullreport()` on the `rook` mgr module. With Rook v1.20.7 that call raises `NotImplementedError` roughly every 15 seconds, producing a crash storm (Rook issue #18124, tracker 79106). The pass disabled the `rook` mgr module in `ceph-cluster.yaml` (`mgr.modules`, `name: rook`, `enabled: false`) to remove an unconditional crash source at the source.

This is a removal of the crash source, not a mute. The crashes previously drove `RECENT_MGR_MODULE_CRASH` to 4018 records. With the module disabled, no new crashes are generated, and section 3 archives the backlog.

### Trade-off

While the `rook` mgr module is disabled, `ceph orch` CLI commands and the Ceph dashboard orchestrator integration are unavailable. Day-to-day RBD, CephFS, and RGW data services are unaffected.

### Exit criteria to re-enable

Re-enable the `rook` mgr module only when Ceph ships the ceph/ceph#70967 backport inside a released 20.2.x. Confirm the running image (`quay.io/ceph/ceph:v20.2.4` today) includes the fix, then flip `enabled: false` back to `true` and reconcile. Until then, leave it disabled.

## 5. Device-class truth and pool re-home

### What was wrong

OSD hardware on `work-00` through `work-03` (`/dev/sdb`, which maps to `osd.4` to `osd.7`) is rotational HDD. `ceph osd metadata` showed `rotational=1` and `bluestore_bdev_type=hdd`, but the CephCluster CR declared `deviceClass: ssd` for those nodes. The class label was untruthful hardware metadata. `osd.8` (`unraid-worker`, `/dev/sda`) is genuinely `rotational=0` and correctly stays `ssd`. `osd.0` to `osd.3` on `melusine` are auto-detected and untouched.

### The declarative fix and the runtime fix

The CephCluster CR nodes for `work-00` to `work-03` were corrected to `deviceClass: hdd`. That edit alone is not enough:

**Rook v1.20.7 does NOT re-home an existing CephBlockPool's CRUSH rule when `spec.deviceClass` changes.** After the CR edit reconciled, the live `CephBlockPool` objects showed `deviceClass: hdd` and Rook logged a successful pool reconcile, yet `ceph osd crush rule dump` still showed `take default~ssd`. The actual CRUSH rule move was performed at runtime by `Job/rook-ceph-reclass-v1` (`ceph-reclass-job.yaml`), which reclassified `osd.4` to `osd.7` one at a time and re-homed both pools.

### Why the pools had to move

`ceph-blockpool-ssd` and `ceph-blockpool-nvme` are `replicated.size: 3` with `failureDomain: host`, pinned to the `ssd` class. After reclassifying `osd.4` to `osd.7` to `hdd`, the `default~ssd` bucket held only `osd.3` (`melusine`) and `osd.8` (`unraid-worker`), two hosts. A size-3 host-failure-domain pool cannot stay healthy on two hosts, so both pools would have gone permanently degraded. The re-home to a rule that takes `default~hdd` was mandatory and had to happen in the same window as the reclass.

The reclass Job orders the work as: reclass `osd.4`, `osd.5`, `osd.6`, then re-home both pools to `default~hdd`, then reclass `osd.7`. This keeps `default~ssd` at three hosts (`osd.3`, `osd.7`, `osd.8`) until the pools no longer need it.

### End state

`osd.4` to `osd.7` are class `hdd`; `osd.3` and `osd.8` remain class `ssd`. Both `ceph-blockpool-ssd` and `ceph-blockpool-nvme` are now `deviceClass: ssd` at `replica 2` / `min_size 1`, and resolve to the `ceph-blockpool-ssd-ssd` / `ceph-blockpool-nvme-ssd` rules whose `steps` take `default~ssd`. The old canonical rules (`ceph-blockpool-ssd`, `ceph-blockpool-nvme`), which take `default~hdd`, are retained for rollback. No degraded, undersized, or stale placement groups.

### 2026-10-08: reversal - SSD pools re-pinned to the real ssd class

The earlier re-home to `default~hdd` was a correctness fix for the misleading device class, but it left the latency-sensitive tier on rotational media. The media *arr configs and the six CNPG databases need real SSD latency, so `ceph-blockpool-ssd` and `ceph-blockpool-nvme` were repointed from `default~hdd` back to `default~ssd` on 2026-10-08.

The move is forced to `replica 2`. `default~ssd` holds exactly `osd.3` (`melusine`) and `osd.8` (`unraid-worker`), two hosts, so a `failureDomain: host` pool can never satisfy `replica 3`. Both pools therefore run `replicated.size: 2` with `requireSafeReplicaSize: false` and `target_size_ratio: "0.04"`.

Rook v1.20.7 does not re-home an existing pool's CRUSH rule when `spec.deviceClass` changes (the same gap described above). The rule move is performed at runtime by `Job/rook-ceph-rehome-ssd-v2`, which is idempotent: it exits 0 without mutation if both pools already resolve to rules containing `default~ssd`. The old canonical `default~hdd` rules are left in place for rollback (section 8).

End-state verification now runs through `Job/rook-ceph-endstate-verify-v2`, which asserts the SSD rule and the replica-2 sizing (section 9).

## 6. Flux substitution gotcha (important follow-up)

The `rook-ceph-cluster` Flux Kustomization (`kubernetes/operators/rook-ceph/cluster/ks.yaml`) disables Flux post-build substitution:

```yaml
labels:
  substitution.flux.home.arpa/disabled: "true"
```

The reason is that the toolbox and Job scripts contain shell variables such as `${ROOK_CEPH_USERNAME}`, `${CEPH_CONFIG}`, and `${KEYRING_FILE}`. With substitution enabled, Flux v2.9.5 silently blanks unknown `${VAR}` expressions (non-strict mode), which would corrupt those scripts at render time.

The consequence is that `${SECRET_DOMAIN}` is also left unsubstituted in this Kustomization. That is why `spec.hosting.dnsNames` was removed from `ceph-object-store.yaml`; leaving it would have produced a literal `${SECRET_DOMAIN}` hostname.

Future fix: escape the shell variables as `$${VAR}` so Flux leaves them alone, then re-enable substitution on the Kustomization, and only then restore `dnsNames` using `${SECRET_DOMAIN}`.

## 7. Slow-op OSD (`BLUESTORE_SLOW_OP_ALERT`)

Task 7 investigated this warning in depth. Full detail is in `.sisyphus/evidence/task-7-slow-osd-diagnostics.md` and the decision is in `.sisyphus/evidence/task-7-branch-decision.txt`.

### Findings

- The alert names `osd.8` on `unraid-worker`, stable across 6 of 6 samples over roughly five minutes. The apparent "flap" is between two different checks: `BLUESTORE_SLOW_OP_ALERT` (always `osd.8`) and the classic transient `SLOW_OPS` (sometimes `osd.1` or `osd.2`).
- `osd.8` is already SSD-backed. `ceph osd metadata` shows `rotational=0`, `bluestore_bdev_type=ssd`, `bluefs_single_shared_device=1`, `bluefs_dedicated_db=0`. Its DB and WAL are collocated on the already-SSD data device.
- The decisive counters (`slow_committed_kv_count=1208`, `slow_aio_wait_count=50`) were static over a live 47 second window while transaction count grew by more than 800, so the condition is residual and sticky rather than worsening.
- The elevated field is `state_aio_wait_lat` (about 11.7 ms, roughly ten times peers), which points at block-device I/O wait on the QEMU virtual disk. The RocksDB sync path is actually the fastest of the sampled OSDs (`submit_sync_latency` about 3.99 ms), so this is not a DB or WAL placement problem.
- All SMART status checks pass, there is no `DEVICE_HEALTH` warning, BlueFS is 94.3 percent free, and allocator fragmentation is about 0.05 percent.

### Second fault: melusine was blocklisted

Even after the pool was writable the volume would not attach: the CSI node
plugin returned `rados: ret=-108, Cannot send after transport endpoint
shutdown`, and `ceph osd blocklist ls` held a three-year entry for the whole
node plus 23 stale per-session entries for dead pod IPs:

    cidr:192.168.1.148:0/32 2029-11-24T22:17:44

`ceph osd blocklist clear` removed them. (The `rm` subcommand cannot parse the
`cidr:...:0/32` form on Ceph 20.2.5, so `clear` is the practical route.) After
that the images mapped and the filesystems mounted `r/w`. A long-lived node
blocklist makes every RBD volume on that node look read-only, so check
`ceph osd blocklist ls` before treating `-108` as a storage failure.

### Outcome

`authentik-db-2` recovered through WAL replay and reached "database system is
ready to accept connections"; both `authentik-server` pods returned 2/2 and
`/-/health/live/` plus `/-/health/ready/` return 200. `authentik-db-1` did not:
its PGDATA is from 2026-11-21 on timeline 44 with no valid checkpoint
(`could not locate a valid checkpoint record at 12D/4D000028`) and the WAL
restore refuses the primary's newer timeline (45/46). That replica needs a
re-clone from the primary (delete its PVC and let CNPG rebuild it); the running
service does not depend on it.

### Decision

T7b (metadataDevice reprovision) is **NO-GO** and void. The slow OSD is already SSD-backed, so a metadata device would provide no benefit, and `osd.8` is a no-touch guardrail. The only HDDs where a metadata device could theoretically help (`osd.0` to `osd.2`) are also no-touch (`melusine`), and `osd.4` to `osd.7` are not slow.

### Fallback

Monitor, do not mutate. Re-sample `ceph tell osd.8 perf dump bluestore` for the `slow_*` counters and `state_aio_wait_lat`. Re-open the decision only if `slow_committed_kv_count` or `slow_aio_wait_count` start increasing and the alert outlives its sticky window. Investigate the Proxmox and QEMU virtual-disk I/O path on `unraid-worker` (disk cache mode, SATA/AHCI controller, host contention); the bottleneck is device-level and out of scope for a Ceph metadata change. Do not touch `melusine` or `osd.8` while the guardrail stands.

## 8. Rollback playbook

### CRUSH checkpoint

Before any mutation, `Job/rook-ceph-reclass-v1` exported the CRUSH map and logged it as base64 between the markers `CRUSHMAP_CHECKPOINT_BASE64_BEGIN` and `CRUSHMAP_CHECKPOINT_BASE64_END`. Retrieve it from the Job logs:

```bash
kubectl -n rook-ceph logs job/rook-ceph-reclass-v1 \
  | sed -n '/CRUSHMAP_CHECKPOINT_BASE64_BEGIN/,/CRUSHMAP_CHECKPOINT_BASE64_END/p' \
  | sed '1d;$d' | base64 -d > crush.checkpoint.bin
```

The checkpoint was taken while `previousHealth: HEALTH_ERR` was observed, so treat it as a structural safety net rather than a known-good health snapshot. The reclass Job also gated every step on the absence of `PG_DEGRADED`, `PG_AVAILABILITY`, and `PG_DAMAGED`, so it never proceeded through real degradation.

### Reverting device classes

To return `osd.4` to `osd.7` to the `ssd` class:

```bash
for osd in 4 5 6 7; do
  ceph osd crush rm-device-class "${osd}"
  ceph osd crush set-device-class ssd "${osd}"
done
```

Revert one OSD at a time and check for degraded placement groups between steps, the same way the forward Job did.

### Reverting pool rules

The pools currently resolve to the `-ssd` rules (`ceph-blockpool-ssd-ssd`, `ceph-blockpool-nvme-ssd`) that take `default~ssd`. The old canonical rules (`ceph-blockpool-ssd`, `ceph-blockpool-nvme`) were retained for exactly this rollback; they take `default~hdd`. To roll the pools back, repoint them to those retained rules:

```bash
ceph osd pool set ceph-blockpool-ssd crush_rule ceph-blockpool-ssd
ceph osd pool set ceph-blockpool-nvme crush_rule ceph-blockpool-nvme
```

Restoring `replicated.size: 3` is a separate decision: do it only once `default~ssd` again holds at least three hosts. With `default~ssd` at just `osd.3` and `osd.8`, a size-3 host-failure-domain pool would degrade permanently, which is why the pools run replica 2 today.

### setcrushmap caveats

Applying the checkpoint with `ceph osd setcrushmap -i crush.checkpoint.bin` restores bucket topology and device classes in one shot, but it is a blunt instrument:

- Pools store their `crush_rule` by **numeric id**, not by name. If the restored map renumbers rules, a pool can point at the wrong rule or a nonexistent id. Always follow a `setcrushmap` restore with `ceph osd pool ls detail` and `ceph osd crush rule dump` to confirm every pool's rule and its `item_name` are what you expect.
- Prefer the targeted class and rule commands above unless the map is badly corrupted.

### OSD class re-assert on restart

`osd_class_update_on_start` defaults to `true` in Ceph. That means an OSD restart may re-assert the device class auto-detected from the hardware, overwriting a manual `set-device-class`. After any OSD restart, re-check `ceph osd crush tree --show-shadow` and `ceph osd tree`. The CephCluster CR now declares `hdd` for `work-00` to `work-03`, so a restart should agree with the corrected class rather than undo it, but verify.

## 9. Verification

### Running the end-state Job

`kubernetes/operators/rook-ceph/cluster/app/ceph-endstate-verify.yaml` defines `Job/rook-ceph-endstate-verify-v3`. It runs read-only assertions, prints `PASS:` or `FAIL:` for each check, and exits non-zero if any check fails.

```bash
kubectl -n rook-ceph wait --for=condition=complete job/rook-ceph-endstate-verify-v3 --timeout=600s
kubectl -n rook-ceph logs job/rook-ceph-endstate-verify-v3
```

A passing run ends with `RESULT: PASS (all checks passed)`. A failing run ends with `RESULT: FAIL` and lists the failed checks with their observed output.

This Job also has no `ttlSecondsAfterFinished`, so a completed run persists and Flux does not re-create it (see section 3). The `no PG degradation` check retries up to 6 times with 15 seconds between tries, so a transient `peering`/`remapped`/`laggy` sample cannot produce a false failure; `undersized`, `incomplete`, `stale`, and `PG_DAMAGED` still fail immediately.

### What the Job asserts

- `ceph health --format=json` status is `HEALTH_WARN`.
- `AUTH_INSECURE_CLIENT_KEY_TYPE` is present, unmuted, and count 4.
- `AUTH_INSECURE_KEYS_ALLOWED` and `AUTH_INSECURE_KEYS_CREATABLE` are present and muted.
- `BLUESTORE_SLOW_OP_ALERT` is present as the accepted residual.
- `RECENT_MGR_MODULE_CRASH` is absent.
- No health code outside {`AUTH_INSECURE_CLIENT_KEY_TYPE`, `AUTH_INSECURE_KEYS_ALLOWED`, `AUTH_INSECURE_KEYS_CREATABLE`, `BLUESTORE_SLOW_OP_ALERT`} is present. The transient `SLOW_OPS` check is tolerated with a comment, see section 1.
- `ceph mgr module ls` does not list `rook` as enabled.
- Unarchived crash count is 0 (`ceph crash ls-new --format=json` has length 0).
- `osd.4` to `osd.7` sit under `default~nvme`; `osd.3` and `osd.8` under `default~ssd` in `ceph osd crush tree --show-shadow`.
- `ceph-blockpool-nvme` takes `default~nvme` (rule `ceph-blockpool-nvme-nvme`) and `ceph-blockpool-ssd` takes `default~ssd` (rule `ceph-blockpool-ssd-ssd`); both resolve to a canonical `ceph-blockpool-*` rule. The old `default~hdd` rules are retained for rollback (section 8).
- Both media pools show `size 1` and `min_size 1` since the 2026-11-25 single-copy change (section 14); `ceph-blockpool` shows `size 2`. The Job file still asserts the pre-2026-11-25 `size 2` and must be bumped to a `-v4` Job once the cluster is back inside the accepted end state.
- `ceph health detail` shows no PG degradation. A transient `PG_AVAILABILITY` (`peering`/`remapped`/`laggy`) is retried up to 6 times with 15s between tries and passes on the first clean sample; persistent `PG_AVAILABILITY`, or any `undersized`/`incomplete`/`stale`/`PG_DEGRADED`/`PG_DAMAGED`, fails.
- `ceph osd tree` shows `osd.4` to `osd.7` with class `nvme`.

### Accepted-warning note

The verification Job asserts the accepted end state described in section 1, not the plan's original literal "exactly 3 warnings" target. Task 7 returned NO-GO for the slow-op OSD, so `BLUESTORE_SLOW_OP_ALERT` is an accepted fourth code. The only genuinely unresolved warning is `AUTH_INSECURE_CLIENT_KEY_TYPE`, and it is kernel-gated per section 2.

## 10. NVMe tier: worker NVMe drives promoted to the `nvme` class (2026-10-08)

### What was wrong

`work-00` to `work-03` each carry a 250GB WD Blue SN570 NVMe, passed through to
the VMs as whole-disk virtio-scsi LUNs (`scsi1` in the VM config). Proxmox does
not set `ssd=1` on that disk, so the guest reports `rotational=1`, and Ceph
provisioned `osd.4` to `osd.7` with class `hdd`. The pool named
`ceph-blockpool-nvme` therefore ran on `default~ssd` (`osd.3` melusine +
`osd.8` unraid-worker), not on the NVMe drives.

### The fix

- `Job/rook-ceph-reclass-nvme-v1` reclassed `osd.4` to `osd.7` from `hdd` to
  `nvme` one at a time with PG gates, then created `ceph-blockpool-nvme-nvme`
  (`default~nvme`) and repointed `ceph-blockpool-nvme` onto it.
- `CephCluster` now declares `deviceClass: nvme` for `work-00..03` and
  `CephBlockPool/ceph-blockpool-nvme` declares `deviceClass: nvme`. The
  CephCluster field records the truth; the live class move is done by the Job
  because Rook only re-homes a pool's CRUSH rule on `spec.deviceClass` changes
  when `spec.enableCrushUpdates: true` (deliberately unset).
- End state: `hdd` = osd.0-2, `ssd` = osd.3 + osd.8, `nvme` = osd.4-7.
  `ceph-blockpool-economy` (rule `default~hdd`, 8KiB) remapped onto osd.0-2;
  `ceph-blockpool` and all RGW/CephFS/mgr pools use classless `default` rules
  and did not move.

### Retained rules and rollback

`deleteUnusedCrushRules: false` in the operator HelmRelease keeps Rook's
`CleanupUnusedCrushRules` from deleting unreferenced rules. Rollback is:
repoint `ceph-blockpool-nvme` to `ceph-blockpool-nvme-ssd` (and optionally
reclass osd.4-7 back to `hdd`); the old `ceph-blockpool-nvme` (`default~hdd`)
canonical rule is also retained.

### Capacity / durability note

`ceph-blockpool-nvme` is replica 2 / min_size 1 on four OSDs that all live on
the same Proxmox host (`zone pve`), so replica 3 would not protect against PVE
host loss. Treat it as a single-physical-host performance tier, not permanent
storage.

### OSD restart check

After the migration, `osd.4` was restarted (pod delete) and the class stayed
`nvme`: `osd_class_update_on_start` re-asserts a class on start, but Ceph treats
the resulting `-EBUSY` (class already bound) as success. Re-check
`ceph osd tree` after any OSD restart.

## 12. Volume snapshot retention and orphan reclamation

Verified 2026-11-17.

### Failure mode

`volume-snapshot-automation` in `rook-ceph` snapshots every PVC on the Ceph
storage classes daily. It deleted `VolumeSnapshot` objects past the retention
window, but the default `VolumeSnapshotClass` (`ceph-block-snapshot`) used
`deletionPolicy: Retain`. A deleted `VolumeSnapshot` therefore left its
`VolumeSnapshotContent` and the backing `csi-snap-*` RBD image in the pool
forever. At the point this was found, `ceph-blockpool` held 8,991
`csi-snap-*` images against 59 volumes and 6,450 contents pointed at
snapshots that no longer existed.

Consequences: the SSD/NVMe OSDs reached 79-95% while the HDD OSDs sat at 5-8%.
`osd.5` crossed `full_ratio` (0.95), Ceph flagged 23 pools `full`, and every
CephFS subvolume metadata write began failing with
`rados: ret=28, No space left on device`. Any pod that had not already mounted
`erpnext-sites` stayed in `ContainerCreating`.

### Durable fixes (committed)

| Change | File |
|---|---|
| Retention 30 days -> 3 days | `kubernetes/operators/rook-ceph/cluster/app/backup-strategy-enhanced.yaml` |
| Default class `Retain` -> `Delete` | `kubernetes/operators/rook-ceph/cluster/app/volume-snapshot-class.yaml` |
| `ceph-block-economy` added to the sweep | `backup-strategy-enhanced.yaml` |

Retain-based snapshots are not backups: they share the failure domain of the
data they protect. Off-cluster copies stay with VolSync/restic to RustFS.

### Reclaiming already-leaked snapshots

1. List contents whose `volumeSnapshotRef` is absent from
   `kubectl get volumesnapshot -A`.
2. The RBD image is `csi-snap-<last 5 UUID groups of status.snapshotHandle>`.
   Delete it with `rbd snap purge` then `rbd rm --no-progress`.
3. Delete the content: patch `metadata.finalizers` to `[]`, then delete it.

Do not trust `rbd ls` for progress: after `rbd rm` the pool directory can keep
stale names. Confirm with `rbd info <image>` (returns `(2) No such file or
directory` when gone).

The images are thin clones, so expect only ~10-30 MiB reclaimed per snapshot.
Deleting them buys headroom, it does not substitute for capacity.

### Blocklist gotcha

A Ceph blocklist entry can outlive the incident that created it. On
2026-11-17 a `cidr:192.168.1.148:0/32` entry for `melusine` was set to expire
in 2029; every CephFS mount from that node failed with
`rados: ret=-108, Cannot send after transport endpoint shutdown` long after
the pools had free space. `ceph osd blocklist rm` does not match a `cidr:`
entry (`<ip> isn't blocklisted`), so the practical recovery is
`ceph osd blocklist clear`. Prefer clearing over leaving a node isolated.

### Capacity note

Replica 3 with host failure domain means each PG needs three distinct hosts.
The melusine HDDs can contribute at most one replica per PG, so roughly two
thirds of `ceph-blockpool` must fit on the 2.2 TiB SSD/NVMe class. Raising
`full_ratio` to 0.96 restores writes but only buys the difference up to that
ratio; it is a temporary lever, not capacity. Reduce replica count, add flash
OSDs, or move bulk PVCs to `ceph-block-economy` to change the arithmetic.

## 13. Automated space reclamation (2026-11-20)

### One-time cleanup performed

The historical `VolumeSnapshotContent` leak was cleaned on 2026-11-20:

- `VolumeSnapshotContent`s dropped from 2,715 to 386, matching the 382 live
  `VolumeSnapshot`s. This is API-only cleanup and frees no Ceph data.
- 45 orphan `csi-snap-*` child images and 1 expired trash image were deleted.
- 92 expired trash images remain. They have snapshot children, so they cannot
  be purged until the orphan-image GC below removes those children.

The one-time RBD deletion was deliberately stopped after it produced slow ops.
Deleting thousands of images through `kubectl exec` is too aggressive for a
degraded cluster; the recurring throttled Job below is the safer path.

### CronJob/ceph-space-reclaim

`kubernetes/operators/rook-ceph/cluster/app/ceph-space-reclaim.yaml` runs daily
at 04:30 UTC. It:

- Deletes `VolumeSnapshotContent`s whose `VolumeSnapshot` no longer exists.
- Removes expired RBD trash one dependency chain at a time. It deliberately
  does not call the unbounded `rbd trash purge`, which stalled the first real
  run.
- Removes orphan `csi-snap-*` images that are not referenced by a live content,
  are older than `MIN_AGE_HOURS`, and have no clone children.
- Logs `ceph df` before and after.

Safety defaults in the manifest:

| Setting | Default | Meaning |
|---|---|---|
| `suspend` | `true` | CronJob is paused until capacity is addressed. |
| `DRY_RUN` | `"false"` | Deletions are enabled; keep `"true"` for a safe inventory-only run. |
| `MIN_AGE_HOURS` | `"24"` | Never touch in-flight snapshots. |
| `MAX_DELETIONS` | `"25"` | Hard cap per run; the next run resumes. |
| `SLEEP_SECONDS` | `"5"` | Throttle between actual deletions. |
| `concurrencyPolicy` | `Forbid` | One run at a time. |

The dry run was validated on 2026-11-20: it found 321 live handles, 1 orphan
content, and 25 orphan child deletions before hitting the cap. The first real
run then stalled in `rbd trash purge` and worsened the already-degraded
cluster, so it was stopped and the CronJob was suspended. Do not remove
`suspend: true` until the capacity problem below is fixed and the
`OSD_BACKFILLFULL` / `PG_RECOVERY_FULL` warnings have cleared.

### This does not solve capacity

At the time of writing `ceph-blockpool` held 651 GiB of live data against a
tier whose effective ceiling is set by the four 233 GiB `work-*` NVMe OSDs.
The HDDs have 9.3 TiB free but can only contribute one replica per PG. The
reclaim Job buys headroom; it does not change the arithmetic. Durable options:

- Move bulk PVCs (`immich-library` 100Gi, `kellnr` 50Gi, `thanos-compact` 50Gi,
  `influxdb` 2x50Gi, `netbootxyz-assets` 50Gi) to `ceph-block-economy` or a
  new erasure-coded pool.
- Add NVMe/SSD OSDs to the `work-*` hosts, or add hosts to the default CRUSH
  root.
- Reduce `ceph-blockpool` replica count only as a deliberate durability
  trade-off. In this topology replica 2 does not increase per-host usable
  capacity because each host still holds one full copy of its share.

Do not treat `full_ratio` changes as a fix; they only move the cliff.

## 14. Single-copy fast tiers (2026-11-25)

### Incident

`authentik-db-1` and `authentik-db-2` crash-looped for 4 days with:

```
chmod /var/lib/postgresql/data/pgdata: read-only file system
```

The volume was mounted `rw` but the ext4 superblock had been forced read-only
after RBD I/O errors (`emergency_ro` in `/proc/mounts`; `ext4_end_bio: I/O
error` and `rbd: write result -16` in the `unraid-worker` kernel log). Both
PVCs live on `ceph-block-ssd` -> `ceph-blockpool-ssd`.

### Why the pool could not heal

`default~ssd` contains exactly two OSDs: `osd.3` (447 GiB, melusine) and
`osd.8` (932 GiB, unraid-worker). At `size 2` every PG needs a slot on both.
`osd.8` was 93.6% full and flagged `backfillfull`, but almost none of that was
this pool:

| OSD | `ceph-blockpool` (1) | `rgw.buckets.data` (13) | `ceph-blockpool-ssd` (11) |
|---|---|---|---|
| osd.8 | 494.7 GiB | 211.4 GiB | 42.4 GiB |
| osd.3 | 23.8 GiB | 7.0 GiB | 311.5 GiB |
| osd.4 | 178.9 GiB | 70.4 GiB | - |

`ceph-blockpool-ssd` only holds ~354 GiB, which fits on `osd.3` alone. The
second copy had nowhere to go, so 13 of 16 PGs stuck at
`active+undersized+degraded+remapped+backfill_toofull` with `acting [3]`, and
the pool reported ~13 GiB of usable space against its 500 GiB quota.

### Decision

The cluster does not have the capacity to keep redundancy on the fast tiers.
The default `ceph-blockpool` (53 PVCs) is the largest consumer and spans every
OSD, so its third copy is also what fills the `ssd`/`nvme` OSDs. Replication was
reduced instead of adding hardware:

| Pool | Before | After | Effect |
|---|---|---|---|
| `ceph-blockpool-ssd` | size 2 | **size 1** | PGs stop needing `osd.8`; pool becomes clean on `osd.3` |
| `ceph-blockpool-nvme` | size 2 | **size 1** | doubles the (tiny) headroom on `osd.4-7` |
| `ceph-blockpool` | size 3, all classes | **size 2, HDD-only** | frees ~640 GiB raw and moves the default pool off the fast classes (separate commit, `ceph-blockpool-hdd-v1`) |

`ceph-blockpool` keeps `min_size: 2`, so a single OSD loss on the default pool
still blocks I/O. That is the price of not keeping a third copy; raise it back
to 3 before relying on the default pool for anything that must survive two
simultaneous OSD failures.

### The upmap pin

At `size 1` CRUSH takes the *first* OSD of the old up set. Eight PGs had
`up [8,3]`, so they would have re-mapped onto `osd.8` - the OSD holding no copy
and no space - and stayed `active+remapped+backfill_toofull` permanently.
`Job/rook-ceph-ssd-single-copy-v2` waits for `size 1`, then pins only the
mismatched PGs to their acting primary with `ceph osd pg-upmap-items <pgid>
<acting_primary>`. No data moves. Clean PGs (including the two that legitimately
live on `osd.8`) are left alone; `osd.8` is expected to fall below
`backfillfull` once the `ceph-blockpool` shrink completes.

### Recovery checklist

1. `flux get kustomizations` - wait for the rook-ceph app to reconcile.
2. `ceph osd pool get ceph-blockpool-ssd size` -> `1`.
3. `kubectl -n rook-ceph wait --for=condition=complete job/rook-ceph-ssd-single-copy-v2` and read its log for `single-copy pin complete`.
4. Delete the CNPG pods so the volumes are unmounted and remounted `rw`
   (a container restart is not enough - the read-only superblock survives it):
   `kubectl -n authentik delete pod authentik-db-1 authentik-db-2`
5. Watch for `database system was not properly shut down; automatic recovery in progress`
   then `database system is ready to accept connections`. I/O errors during
   recovery mean the volume needs a filesystem check.

### Follow-ups

- `Job/rook-ceph-endstate-verify-v3` is a completed one-shot and still asserts
  `size 2` for both media pools. Bump it to a `-v4` Job with `size 1` / `size 2`
  for `ceph-blockpool`, but only once the cluster is back inside the accepted
  end state - re-running it mid-recovery produces a permanently Failed Job.
- `ceph-blockpool` is now HDD-only (`ceph-blockpool-hdd-osd`, `failureDomain:
  osd`, all three HDDs on melusine). `ceph-objectstore.rgw.buckets.data` still
  spans the fast classes; moving it would free the remaining fast-tier space
  and is the route back to redundancy there. See `docs/ceph-hdd-tier-plan.md`.
- The section 13 reclaim CronJob stays suspended until
  `OSD_BACKFILLFULL` / `PG_RECOVERY_FULL` clear.
