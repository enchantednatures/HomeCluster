#!/usr/bin/env bash
# Forced-command target for the photos-ceph-copy SSH key.
#
# Installed on tower at /mnt/cache/system/photos-migration/remote-copy.sh.
# The Kubernetes Job never gets a shell; its key can only invoke this script.
set -u
set -o pipefail

BASE=/mnt/cache/system/photos-migration
CONFIG="$BASE/rclone.conf"
LOCK="$BASE/copy.lock"
LOG="$BASE/copy.log"
STATUS="$BASE/copy.status"

# The Tailscale ingress hostname is not in Unraid's resolver after a reboot.
TSIP=$(tailscale status 2>/dev/null | awk '/ceph-s3-archive/{print $1; exit}')
if [ -n "${TSIP}" ] && ! grep -q 'ceph-s3-archive.rya-bebop.ts.net' /etc/hosts; then
    echo "$TSIP ceph-s3-archive.rya-bebop.ts.net" >> /etc/hosts
fi

# A dead SSH session can leave rclone orphaned even after the wrapper exits.
# Refuse to start a second copy; the Job retries until the old one is gone.
if pgrep -f "[r]clone --config $CONFIG copy /mnt/user/lightroom archive:photos" >/dev/null; then
    echo "an rclone copy is already running" >&2
    exit 75
fi

exec 9>"$LOCK"
if ! flock -n 9; then
    echo "another photo copy is already running" >&2
    exit 75
fi

echo "start $(date -u +%FT%TZ)" | tee -a "$STATUS"

if ! /usr/bin/rclone --config "$CONFIG" mkdir archive:photos; then
    echo "failed to ensure the photos bucket" >&2
    exit 1
fi

# Safe while the lock is held: no copy is active, so this only removes
# orphaned multipart uploads from interrupted runs.
/usr/bin/rclone --config "$CONFIG" cleanup archive:photos || true

# Preserve the one duplicate-photos file that has no size match elsewhere.
if ! /usr/bin/rclone --config "$CONFIG" copyto \
    /mnt/user/lightroom/duplicate-photos/newer/20130704-HDC_2478.JPG \
    archive:photos/_unique/duplicate-photos/newer/20130704-HDC_2478.JPG; then
    echo "failed to copy the unique duplicate file" >&2
    exit 1
fi

# Bound a session to four hours so a dead SSH connection cannot leave an
# unbounded rclone process. The Job reconnects and resumes.
/usr/bin/timeout --signal=TERM --kill-after=30s 14400 \
    /usr/bin/rclone --config "$CONFIG" copy /mnt/user/lightroom archive:photos \
    --exclude "duplicate-photos/**" \
    --transfers 8 \
    --checkers 8 \
    --s3-upload-concurrency 4 \
    --s3-chunk-size 64M \
    --s3-upload-cutoff 4G \
    --retries 10 \
    --low-level-retries 20 \
    --stats 1m \
    --stats-one-line \
    --log-level INFO 2>&1 | tee -a "$LOG"

rc=${PIPESTATUS[0]}
echo "exit=$rc $(date -u +%FT%TZ)" | tee -a "$STATUS"
exit "$rc"
