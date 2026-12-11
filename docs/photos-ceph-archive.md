# Lightroom Photos to Ceph Object Store

Status: **staging copy in progress**, supervised by the `photos-ceph-copy`
Kubernetes Job. The unique ~3.1 TiB library is being copied to the `photos`
bucket on `ceph-objectstore-archive`, using replica 2 on the existing SMR HDDs.
Expected several days at ~5–7 MB/s. The source has **not** been deleted.

## Current destination

| Item | Value |
|------|-------|
| `CephObjectStore` | `rook-ceph/ceph-objectstore-archive` |
| Data pool | `ceph-objectstore-archive.rgw.buckets.data` |
| Layout | `replicated.size: 2`, `failureDomain: osd`, `deviceClass: hdd` |
| Compression | none (photos are already compressed) |
| OSDs | osd.0, osd.1, osd.2 on melusine |
| Bucket | `photos` |
| User | `rook-ceph/photos`, quota 3.5 TiB |
| Endpoint | `https://ceph-s3-archive.rya-bebop.ts.net` (private Tailscale) |
| Max avail | ~4.0 TiB (3.1 TiB unique + ~1.2 TiB existing blockpool ≈ 74% HDD raw) |
| Pool preservation | `preservePoolsOnDelete: true` |

The destination was rebuilt from EC 2+1 to replica 2 because EC on these drives
benchmarked at 2.1 MB/s. Replica 2 benchmarks at up to 12 MB/s and averages
~6–7 MB/s during the real copy.

## Source

| Item | Value |
|------|-------|
| Source | `tower:/mnt/user/lightroom` |
| Size | 6.1 TiB, 306,237 files |
| Unique set being copied | ~3.1 TiB |
| Skipped | `duplicate-photos/` = 3.0 TiB, 207,468 files |

`duplicate-photos/newer` is a de-duplicated copy of the rest of the share.
207,467 of its 207,468 files have a size-identical file elsewhere; three
sampled pairs were byte-identical. The one unmatched file was copied to:

```
archive:photos/_unique/duplicate-photos/newer/20130704-HDC_2478.JPG
```

Do not delete `duplicate-photos/` until the full hash comparison in
[Verifying duplicate-photos](#verifying-duplicate-photos) passes.

## Why the HDD tier is slow

| OSD | Device | Model | Type |
|-----|--------|-------|------|
| osd.0 | `sda` | Seagate `ST4000DM004-2CV1` | SMR |
| osd.1 | `sdc` | Seagate `ST3000DM001-1ER1` | old CMR |
| osd.2 | `sdd` | WDC `WD40EFAX-68J` | SMR |

Measured:

| Test | Throughput | Average latency |
|------|------------|-----------------|
| EC 2+1, 8 KiB stripe | 2.1 MB/s | 7.0 s |
| Replicated size 2 | 12 MB/s max | 4.1 s |
| EC 2+1, 1 MiB stripe | 0.2 MB/s | 20.9 s |
| Tower source read (`dd`) | 80.8 MB/s | — |

The Unraid array is also mostly SMR:

- `sdb`, `sdc`: `ST8000DM004` — SMR
- `sde`: `ST4000DM004` — SMR
- `sdf`: `WD40EFAX` — SMR
- `sdg`: `WD40EZAZ` — SMR
- `sdh`: `WD4000FYYZ` — CMR, old enterprise

Moving those disks into Ceph later adds **capacity, not speed**. Rebalancing
the existing OSDs does not fix the drive-level SMR write ceiling.

The Unraid array currently shows 2 disabled/invalid disks and no parity device
in `mdstat` (only `md1`–`md6` data disks). SMART passes on the six data disks,
but there is little redundancy. Get the photos off before pulling any array
disk.

## Kubernetes supervisor

The copy is driven by `Job/photos-ceph-copy` in the `photos` namespace. Flux
owns it through `Kustomization/photos-ceph-copy`, created from
`kubernetes/apps/photos/copy/app`.

- `Secret/photos-ceph-copy-ssh` holds the SOPS-encrypted ed25519 private key
  and a pinned `known_hosts` entry for `192.168.1.241`.
- Tower authorizes the public key with a forced command:
  `command="/mnt/cache/system/photos-migration/remote-copy.sh"` and
  `from="192.168.1.0/24,10.244.0.0/16,10.69.0.0/16"`. The key cannot open a
  shell or run arbitrary rclone commands.
- The wrapper is `scripts/photos-ceph-remote-copy.sh`, installed at
  `/mnt/cache/system/photos-migration/remote-copy.sh`. It restores the
  Tailscale `/etc/hosts` entry, takes `flock`, runs `rclone mkdir`/`cleanup`/
  `copyto`, then splits the copy into three concurrent streams:
  `photos/`, `house_of_moonmoth/`, and everything else. Each stream has its own
  `copy-a.log`/`copy-b.log`/`copy-c.log`; the combined `copy.log` tails them
  into the pod log.
- The Job runs `ssh -tt` in a retry loop. The PTY means deleting the pod sends
  SIGHUP to the remote copy; the replacement pod reconnects and resumes.
  `flock` prevents overlapping copies.
- The Job is pinned to `node-role.kubernetes.io/worker` so it stays off the
  flapping `gateway-1` node.
- The wrapper refuses to start if an rclone copy is already running (`pgrep`)
  and bounds each session to four hours (`timeout`); the Job reconnects and
  resumes. This prevents a dead SSH session from leaving an unbounded orphan.
- The Job uses `alpine:3.25` only as an SSH client; rclone still executes on
  tower with local disk reads.

### Monitoring

```bash
kubectl -n photos get job,pod
kubectl -n photos logs -f job/photos-ceph-copy
```

On tower:

```bash
BASE=/mnt/cache/system/photos-migration
tail -2 "$BASE/copy-a.log"
tail -2 "$BASE/copy-b.log"
tail -2 "$BASE/copy-c.log"
tail -5 "$BASE/copy.log"
tail -3 "$BASE/copy.status"
rclone --config "$BASE/rclone.conf" size archive:photos
```

If the Job/pod is deleted, Flux recreates the Job on the next reconcile, or
force it:

```bash
flux reconcile kustomization photos-ceph-copy --with-source
```

Because the Job template is immutable, changing it in Git requires deleting
the old Job before reconciling; the new Job starts from the bucket state.

### The running command

The wrapper runs with `BASE=/mnt/cache/system/photos-migration`:

```bash
rclone --config "$BASE/rclone.conf" mkdir archive:photos
rclone --config "$BASE/rclone.conf" cleanup archive:photos
rclone --config "$BASE/rclone.conf" copyto \
  /mnt/user/lightroom/duplicate-photos/newer/20130704-HDC_2478.JPG \
  archive:photos/_unique/duplicate-photos/newer/20130704-HDC_2478.JPG

# Three streams, started together; the group is bounded by timeout:
# A: photos/                         -> copy-a.log
# B: house_of_moonmoth/              -> copy-b.log
# C: everything else (root files...) -> copy-c.log
timeout --signal=TERM --kill-after=30s 14400 bash -c 'run_copies'
```

Each stream uses `--transfers 4 --checkers 4 --s3-upload-concurrency 2` and
the shared `--s3-chunk-size 64M`, `--s3-upload-cutoff 4G`, retry, and INFO
settings. A/B use `--include` for their subtree; C excludes `photos/`,
`house_of_moonmoth/`, and `duplicate-photos/`.

The old `/mnt/cache/system/photos-migration/copy.sh` nohup loop is retired.
If the Job is unavailable, running the wrapper directly on tower is a manual
fallback; it uses the same lock and log:

```bash
/mnt/cache/system/photos-migration/remote-copy.sh
```

## Verification

Compare source and destination by size and hash:

```bash
rclone --config /mnt/cache/system/photos-migration/rclone.conf check \
  /mnt/user/lightroom archive:photos \
  --exclude "duplicate-photos/**" \
  --one-way \
  --missing-on-dst /tmp/photos-missing.txt
```

For an irreplaceable archive, follow with a full read-back:

```bash
rclone --config /mnt/cache/system/photos-migration/rclone.conf check \
  /mnt/user/lightroom archive:photos \
  --exclude "duplicate-photos/**" \
  --download
```

Store a manifest in the bucket:

```bash
rclone --config /mnt/cache/system/photos-migration/rclone.conf lsjson -R archive:photos --hash \
  > /tmp/photos-manifest.json
rclone --config /mnt/cache/system/photos-migration/rclone.conf copyto \
  /tmp/photos-manifest.json archive:photos/_manifests/photos-manifest.json
```

Only after the check passes should the source be considered safe to delete.
The current decision is **copy only, no source deletion**.

## Verifying duplicate-photos

Size matching is not proof for 3 TB of photos. Before deleting
`duplicate-photos/`, hash both sides and confirm every duplicate hash exists
in the unique set:

```bash
rclone hashsum sha256 /mnt/user/lightroom \
  --exclude "duplicate-photos/**" \
  --output-file /tmp/hashes-rest.txt

rclone hashsum sha256 /mnt/user/lightroom/duplicate-photos \
  --output-file /tmp/hashes-dupe.txt
```

`rclone hashsum` reads every byte; expect several hours for the 6.1 TiB. Check
that each hash in `/tmp/hashes-dupe.txt` appears in `/tmp/hashes-rest.txt`. The
one known unmatched JPG is already preserved under `_unique/`.

## Later: moving the Unraid disks into Ceph

The Unraid disks are mostly SMR, so this is a capacity move, not a performance
move. Do it only after the photos are verified in Ceph and the array is
healthy.

1. Ensure each disk's data is fully off the array (or moved to other array
   disks) and the array is in a safe state.
2. Stop the array, remove the disk, wipe it, and attach it to a Ceph node.
3. Add it to `CephCluster.spec.storage.nodes` with a distinct device class,
   for example `hdd-cold`, then wait for Rook to create the OSD.
4. Create a cold pool/object store on `hdd-cold`, or repoint the existing
   archive pool's CRUSH rule. Rebalancing 3.1 TiB on SMR will take days to
   weeks and will compete with the archive; throttle backfill and avoid deep
   scrubs during the move.

If performance matters, the better upgrade is still **2×8 TB CMR** in
`melusine` (WD Red Plus `WD80EFPX`, IronWolf `ST8000VN004`, or Toshiba N300
`HDWG480`). Add them with `deviceClass: hdd-fast`, then recreate or repoint
the archive pool. The current SMR archive remains the verified source until
the new store passes its own checks.

## Cleanup / rollback

- Remove the `photos` app from Git (`kubernetes/apps/photos/`) and reconcile.
  Flux prunes the Job and the SSH Secret. The namespace has
  `kustomize.toolkit.fluxcd.io/prune: disabled`; delete it manually if you no
  longer want it.
- Remove the `photos-ceph-copy` forced-command line from
  `/boot/config/ssh/root/authorized_keys` on tower. A timestamped backup was
  made before the key was added.
- Delete the `photos-ceph-copy-ssh` Secret; it contains the private key.
- Remove `/mnt/cache/system/photos-migration/rclone.conf` (the `photos` user
  keys) when verification is done. The wrapper script/logs can be removed too.
- Remove the temporary `ceph-s3-archive.rya-bebop.ts.net` `/etc/hosts` entry
  from `tower` when it is no longer needed.
- Do not leave the `photos-ceph-copy` app in Git after the Job finishes:
  `ttlSecondsAfterFinished` deletes the completed Job after 7 days, and Flux
  would recreate it on the next reconcile.
- The store has `preservePoolsOnDelete: true`; deleting the CR will not delete
  the pools automatically.
- Bucket versioning is not enabled (the MinIO client download was unavailable).
  Consider enabling it through the S3 API later; rclone does not expose
  `PutBucketVersioning`.
