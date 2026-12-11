#!/usr/bin/env bash
# Forced-command target for the photos-ceph-copy SSH key.
#
# Installed on tower at /mnt/cache/system/photos-migration/remote-copy.sh.
# The Kubernetes Job never gets a shell; its key can only invoke this script.
#
# The copy is split into three top-level streams so one slow subtree does not
# block the rest. The SMR HDDs are still the hard limit.
set -u
set -o pipefail

BASE=/mnt/cache/system/photos-migration
CONFIG="$BASE/rclone.conf"
LOCK="$BASE/copy.lock"
LOG="$BASE/copy.log"
STATUS="$BASE/copy.status"
LOGA="$BASE/copy-a.log"
LOGB="$BASE/copy-b.log"
LOGC="$BASE/copy-c.log"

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

: > "$LOGA"
: > "$LOGB"
: > "$LOGC"
touch "$LOGA" "$LOGB" "$LOGC"

# Stream the three per-stream logs into the pod log and the combined log.
tail -F "$LOGA" "$LOGB" "$LOGC" 2>/dev/null | tee -a "$LOG" &
TAIL_PID=$!

run_copies() {
    /usr/bin/rclone --config "$CONFIG" copy /mnt/user/lightroom archive:photos \
        --include "/photos/**" \
        --transfers 4 \
        --checkers 4 \
        --s3-upload-concurrency 2 \
        --s3-chunk-size 64M \
        --s3-upload-cutoff 4G \
        --retries 10 \
        --low-level-retries 20 \
        --stats 1m \
        --stats-one-line \
        --log-level INFO > "$LOGA" 2>&1 &
    PA=$!

    /usr/bin/rclone --config "$CONFIG" copy /mnt/user/lightroom archive:photos \
        --include "/house_of_moonmoth/**" \
        --transfers 4 \
        --checkers 4 \
        --s3-upload-concurrency 2 \
        --s3-chunk-size 64M \
        --s3-upload-cutoff 4G \
        --retries 10 \
        --low-level-retries 20 \
        --stats 1m \
        --stats-one-line \
        --log-level INFO > "$LOGB" 2>&1 &
    PB=$!

    /usr/bin/rclone --config "$CONFIG" copy /mnt/user/lightroom archive:photos \
        --exclude "/photos/**" \
        --exclude "/house_of_moonmoth/**" \
        --exclude "duplicate-photos/**" \
        --transfers 4 \
        --checkers 4 \
        --s3-upload-concurrency 2 \
        --s3-chunk-size 64M \
        --s3-upload-cutoff 4G \
        --retries 10 \
        --low-level-retries 20 \
        --stats 1m \
        --stats-one-line \
        --log-level INFO > "$LOGC" 2>&1 &
    PC=$!

    wait "$PA"; RA=$?
    wait "$PB"; RB=$?
    wait "$PC"; RC=$?

    if [ "$RA" -ne 0 ] || [ "$RB" -ne 0 ] || [ "$RC" -ne 0 ]; then
        return 1
    fi
    return 0
}
export -f run_copies
export CONFIG LOGA LOGB LOGC

# Bound the whole three-stream session so a dead SSH connection cannot leave
# unbounded rclone processes. The Job reconnects and resumes.
/usr/bin/timeout --signal=TERM --kill-after=30s 14400 bash -c 'run_copies'
RC=$?

kill "$TAIL_PID" 2>/dev/null || true
wait "$TAIL_PID" 2>/dev/null || true

echo "exit=$RC $(date -u +%FT%TZ)" | tee -a "$STATUS"
exit "$RC"
