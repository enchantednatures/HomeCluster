# Lightroom Photos to Ceph Object Store

Status: **blocked on hardware**. The source and destination paths are validated,
but the current HDD tier cannot absorb the library at a usable speed.

## What is being moved

| Item | Value |
|------|-------|
| Source | `tower:/mnt/user/lightroom` (Unraid share) |
| Size | 6.1 TiB, 306,237 files |
| Unique set | ~3.1 TiB after excluding `duplicate-photos/` |
| Duplicate set | `duplicate-photos/` = 3.0 TiB, 207,468 files |
| Target | `photos` bucket on a dedicated HDD-backed Ceph object store |

`duplicate-photos/newer` is a de-duplicated copy of the rest of the share. A
size scan showed 207,467 of its 207,468 files have a size-identical file
elsewhere in the share; three sampled pairs were byte-identical. The single
unmatched file is:

```
/mnt/user/lightroom/duplicate-photos/newer/20130704-HDC_2478.JPG  (1.2 MiB)
```

Copy that file separately (for example to
`archive:photos/_unique/duplicate-photos/newer/`) before deleting the duplicate
folder. Do not delete the duplicate folder until the full hash comparison in
[Verifying duplicate-photos](#verifying-duplicate-photos) passes.

## Why the first attempt was stopped

The existing `ceph-objectstore-archive` object store was created on the `hdd`
device class. All three HDD OSDs are on `melusine`, and their models are:

| OSD | Device | Model | Type |
|-----|--------|-------|------|
| osd.0 | `sda` | Seagate `ST4000DM004-2CV1` | **SMR** |
| osd.1 | `sdc` | Seagate `ST3000DM001-1ER1` | old CMR |
| osd.2 | `sdd` | WDC `WD40EFAX-68J` | **SMR** |

SMR drives are unsuitable for Ceph bulk writes. A 3.1 TiB copy was stopped
after ~831 MiB. Measured on the live cluster:

| Test | Throughput | Average latency |
|------|------------|-----------------|
| EC 2+1, 8 KiB stripe (default) | 2.1 MB/s | 7.0 s |
| Replicated size 2 | 12 MB/s max | 4.1 s |
| EC 2+1, 1 MiB stripe | 0.2 MB/s | 20.9 s |
| Tower source disk read (`dd`) | 80.8 MB/s | — |

At 12 MB/s the unique set still takes ~3 days; at the EC rate it is weeks. The
drives also show persistent slow-op warnings.

## Target hardware

Add **two 8 TB CMR SATA HDDs** to `melusine`. Eight TB gives 16 TB raw; the
unique 3.1 TiB at replica 2 needs ~6.2 TB, leaving plenty of headroom.

Buy CMR, not SMR. Examples:

- WD Red Plus `WD80EFPX` (CMR)
- Seagate IronWolf `ST8000VN004` (CMR)
- Toshiba N300 `HDWG480` (CMR)

Avoid `WD40EFAX`/`WD80EFAX` (SMR) and Seagate Barracuda `ST*DM004` (SMR).
`melusine` uses a MegaRAID controller; expose the new disks as **JBOD**, as was
done for `noxx` on 2026-12-03, so Talos sees them as individual `/dev/sdX`
devices. Do not create a RAID virtual disk.

> If host-level redundancy is required, put one CMR drive on a second physical
> host instead. Two drives on `melusine` survive a disk failure, not a node
> failure. The same caveat applies to the current SMR HDDs.

## Post-install: add the OSDs

1. Confirm Talos sees both drives and capture their WWNs:

   ```bash
   talosctl -n 192.168.1.148 get disks
   ```

   Use the `naa.` WWID in the node config, for example
   `/dev/disk/by-id/wwn-0x5000c500...`.

2. Add them to the `melusine` node in
   `kubernetes/operators/rook-ceph/cluster/app/ceph-cluster.yaml` with a
   separate device class. Do **not** set `deviceClass` at the node level: that
   would also relabel the existing SMR HDDs and the Kingston SSD.

   ```yaml
         - name: "melusine"
           devices:
             # existing devices...
             - name: "/dev/disk/by-id/wwn-0x<NEW-DRIVE-1>"
               config:
                 deviceClass: hdd-fast
             - name: "/dev/disk/by-id/wwn-0x<NEW-DRIVE-2>"
               config:
                 deviceClass: hdd-fast
           config:
             storeType: bluestore
             metadataDevice: ""
   ```

3. Commit and reconcile:

   ```bash
   git add kubernetes/operators/rook-ceph/cluster/app/ceph-cluster.yaml
   git commit -m "feat(rook-ceph): add CMR hdd-fast OSDs for photo archive"
   git push origin main
   flux reconcile kustomization rook-ceph-cluster --with-source
   ```

4. Verify Rook created the OSDs in the new class:

   ```bash
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd tree
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd df tree
   ```

   Both new OSDs must show `CLASS hdd-fast`. If Rook ignores the per-device
   `deviceClass`, set it at runtime (one OSD at a time) and re-check:

   ```bash
   ceph osd crush set-device-class hdd-fast osd.<id>
   ```

## Post-install: recreate the archive store

The current `ceph-objectstore-archive` data pool was created on `hdd` and
contains only the aborted test copy. Rook does not re-home an existing pool
when `spec.deviceClass` changes, so recreate the store instead of editing the
class in place.

1. Remove the current store, user, and Tailscale ingress from Git and let Flux
   prune them. The pools are preserved by `preservePoolsOnDelete: true`; delete
   them manually only after confirming they hold no wanted data:

   ```bash
   kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph osd pool ls | grep ceph-objectstore-archive
   ```

2. Add a new `CephObjectStore` named `ceph-objectstore-archive` with:

   ```yaml
   spec:
     metadataPool:
       failureDomain: host
       deviceClass: ssd
       replicated: {size: 2, requireSafeReplicaSize: false}
     dataPool:
       failureDomain: osd
       deviceClass: hdd-fast
       replicated: {size: 2, requireSafeReplicaSize: false}
   ```

   Replica 2 is the correct choice for two OSDs. If a third CMR drive is added,
   EC 2+1 is possible and saves space (`dataChunks: 2`, `codingChunks: 1`).

3. Keep the `CephObjectStoreUser/photos` and the `ceph-s3-archive` Tailscale
   ingress. Recreate the `photos` bucket after the store is `Ready`.

## Copy procedure

Run this from `tower`. The object store endpoint is private Tailscale; add a
temporary hosts entry for the Tailscale IP if the tower's resolver does not
have MagicDNS:

```bash
# On tower
grep -q ceph-s3-archive /etc/hosts || \
  echo "<100.x tailscale ip> ceph-s3-archive.rya-bebop.ts.net" >> /etc/hosts
```

Write the rclone config from the Rook secret (do not commit it):

```bash
kubectl -n rook-ceph get secret \
  rook-ceph-object-user-ceph-objectstore-archive-photos \
  -o jsonpath='{.data.AccessKey}' | base64 -d
kubectl -n rook-ceph get secret \
  rook-ceph-object-user-ceph-objectstore-archive-photos \
  -o jsonpath='{.data.SecretKey}' | base64 -d
```

`/tmp/photos-rclone.conf`:

```ini
[archive]
type = s3
provider = Ceph
endpoint = https://ceph-s3-archive.rya-bebop.ts.net
region = default
acl = private
force_path_style = true
access_key_id = <AccessKey>
secret_access_key = <SecretKey>
```

Create the bucket and test a small object:

```bash
rclone --config /tmp/photos-rclone.conf mkdir archive:photos
echo test > /tmp/archive-test.txt
rclone --config /tmp/photos-rclone.conf copyto /tmp/archive-test.txt archive:photos/_migration-test/test.txt
rclone --config /tmp/photos-rclone.conf cat archive:photos/_migration-test/test.txt
rclone --config /tmp/photos-rclone.conf deletefile archive:photos/_migration-test/test.txt
```

Copy the unique library, excluding the duplicate tree and the one unmatched
file (copied separately):

```bash
rclone --config /tmp/photos-rclone.conf copyto \
  /mnt/user/lightroom/duplicate-photos/newer/20130704-HDC_2478.JPG \
  archive:photos/_unique/duplicate-photos/newer/20130704-HDC_2478.JPG

rclone --config /tmp/photos-rclone.conf copy /mnt/user/lightroom archive:photos \
  --exclude "duplicate-photos/**" \
  --transfers 4 \
  --checkers 8 \
  --s3-upload-concurrency 2 \
  --s3-chunk-size 64M \
  --s3-upload-cutoff 4G \
  --retries 10 \
  --low-level-retries 20 \
  --stats 1m \
  --stats-one-line \
  --log-file /tmp/lightroom-archive-copy.log \
  --log-level INFO
```

`rclone copy` is resumable. Do not use `rclone move` until the verification
pass is clean.

## Verification

Compare the source and destination by size and hash:

```bash
rclone --config /tmp/photos-rclone.conf check \
  /mnt/user/lightroom archive:photos \
  --exclude "duplicate-photos/**" \
  --one-way \
  --missing-on-dst /tmp/photos-missing.txt
```

For an irreplaceable archive, follow with a full read-back:

```bash
rclone --config /tmp/photos-rclone.conf check \
  /mnt/user/lightroom archive:photos \
  --exclude "duplicate-photos/**" \
  --download
```

Store a manifest in the bucket:

```bash
rclone --config /tmp/photos-rclone.conf lsjson -R archive:photos --hash \
  > /tmp/photos-manifest.json
rclone --config /tmp/photos-rclone.conf copyto \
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

`rclone hashsum` reads every byte; expect several hours for the 6.1 TiB. Use
`sort`/`join` or a small script to check that each hash in
`/tmp/hashes-dupe.txt` appears in `/tmp/hashes-rest.txt`. The one known
unmatched JPG must be copied to `_unique/` first.

## Cleanup / rollback

- Remove the temporary `/etc/hosts` entry and `/tmp/photos-rclone.conf` from
  the tower when the migration is done.
- The current `ceph-objectstore-archive` (SMR-backed) is a test store. Remove
  it before creating the `hdd-fast` store. Its pools are small and can be
  deleted after verifying they contain only test objects.
- The SMR OSDs remain part of `hdd` and continue to back `ceph-blockpool`.
  Do not put new bulk data on them.
