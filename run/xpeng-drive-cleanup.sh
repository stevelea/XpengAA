#!/bin/bash -eu
#
# xpeng-drive-cleanup.sh - delete verified clips older than the drive retention
# window from the car's drive image, on a schedule.
#
# The archiver itself only reads the drive image through a read-only loop mount
# so the car can keep writing. Deletion needs the image writable, so the gadget
# and the read-only mount are stopped for the duration. That is why this runs
# from xpeng-drive-cleanup.timer at a quiet time (default 04:00) and refuses to
# take the drive until the recorder image has been quiet for the check window.
#
# Safety: only paths listed in the archive index are candidates. The index is
# appended to only after a size-verified copy, so a clip that failed to copy (or
# was never scanned) cannot be reached by this path.
#
# Usage:
#   xpeng-drive-cleanup.sh [--dry-run] [--force]
#   xpeng-drive-cleanup.sh --install-timer
#
# Environment: XPENG_CONF, XPENG_GADGET_IMAGE, XPENG_INDEX_FILE,
#   XPENG_DRIVE_RETENTION_DAYS, XPENG_DELETE_AFTER_UPLOAD,
#   XPENG_CLEANUP_TIME, XPENG_CLEANUP_QUIET_SECONDS,
#   XPENG_CLEANUP_WAIT_SECONDS, XPENG_CLEANUP_MOUNT,
#   XPENG_DELETE_SCHEDULED (the lane skips its old inline deletion when 1)

CONF_FILE="${XPENG_CONF:-/root/teslausb_setup_variables.conf}"
# shellcheck disable=SC1090  # the config location is a runtime choice
if [ -r "$CONF_FILE" ]; then . "$CONF_FILE"; fi

IMAGE="${XPENG_GADGET_IMAGE:-/backingfiles/cam_disk.bin}"
CAM_MOUNT="${CAM_MOUNT:-/mnt/cam}"
MOUNT="${XPENG_CLEANUP_MOUNT:-/mnt/xpeng-cleanup}"
INDEX="${XPENG_INDEX_FILE:-/mutable/xpeng/archive-index.txt}"
RETENTION_DAYS="${XPENG_DRIVE_RETENTION_DAYS:-14}"
DELETE_AFTER_UPLOAD="${XPENG_DELETE_AFTER_UPLOAD:-1}"
TIME="${XPENG_CLEANUP_TIME:-04:00}"
QUIET_SECONDS="${XPENG_CLEANUP_QUIET_SECONDS:-300}"
WAIT_SECONDS="${XPENG_CLEANUP_WAIT_SECONDS:-300}"
GADGET_UNIT="${XPENG_GADGET_UNIT:-xpeng-gadget.service}"
CAM_UNIT="${XPENG_CAM_UNIT:-xpeng-cam.service}"
LOOP_UNIT="${XPENG_LOOP_UNIT:-xpeng-loop.service}"
FSCK="${XPENG_FSCK:-/usr/local/sbin/xpeng-fsck}"
STATUS_FILE="${XPENG_CLEANUP_STATUS:-/var/lib/xpeng/drive-cleanup.json}"
TIMER_FILE="${XPENG_CLEANUP_TIMER_FILE:-/etc/systemd/system/xpeng-drive-cleanup.timer}"
SYSTEMCTL="${XPENG_SYSTEMCTL:-systemctl}"

DRY_RUN=0
FORCE=0

function log { echo "xpeng-drive-cleanup: $*" >&2; }

function valid_time {
  [[ "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]
}

function install_timer {
  if ! valid_time "$TIME"; then
    log "STOP: XPENG_CLEANUP_TIME='$TIME' is not HH:MM"
    exit 1
  fi
  mkdir -p "$(dirname "$TIMER_FILE")"
  cat > "$TIMER_FILE" <<UNIT
[Unit]
Description=XPENGUSB: daily drive cleanup (verified clips past the retention window)

[Timer]
OnCalendar=*-*-* ${TIME}:00
Persistent=true
AccuracySec=1min
Unit=xpeng-drive-cleanup.service

[Install]
WantedBy=timers.target
UNIT
  "$SYSTEMCTL" daemon-reload
  "$SYSTEMCTL" enable xpeng-drive-cleanup.timer >/dev/null 2>&1 || true
  "$SYSTEMCTL" restart xpeng-drive-cleanup.timer
  log "cleanup timer set to daily at $TIME"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --force) FORCE=1; shift ;;
    --install-timer) install_timer; exit 0 ;;
    -h|--help)
      echo "usage: $0 [--dry-run] [--force] | --install-timer" >&2
      exit 2
      ;;
    *)
      log "unknown argument: $1"
      exit 2
      ;;
  esac
done

if [ "$DRY_RUN" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
  log "STOP: run as root for a real cleanup"
  exit 1
fi

function mtime_of {
  stat -c '%Y' "$1" 2>/dev/null || stat -f '%m' "$1" 2>/dev/null || echo 0
}

function image_age {
  local m
  [ -f "$IMAGE" ] || return 0
  m=$(mtime_of "$IMAGE")
  echo $(( $(date +%s) - m ))
}

function write_status {
  local state="$1" deleted="$2" eligible="$3" kept="$4"
  mkdir -p "$(dirname "$STATUS_FILE")" 2>/dev/null || true
  printf '{"ts":%s,"state":"%s","deleted":%s,"eligible":%s,"kept":%s}\n' \
    "$(date +%s)" "$state" "$deleted" "$eligible" "$kept" \
    > "$STATUS_FILE" 2>/dev/null || true
}

function collect_candidates {
  local root="$1" out="$2" rel src m
  : > "$out"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    case "$rel" in
      /*|*..*) continue ;;
      *.mp4|*.MP4) ;;
      *) continue ;;
    esac
    src="$root/$rel"
    [ -f "$src" ] || continue
    m=$(mtime_of "$src")
    [ "$m" -gt 0 ] || continue
    if [ "$m" -le "$CUTOFF" ]; then
      printf '%s\n' "$rel" >> "$out"
    fi
  done < "$INDEX"
}

function wait_for_quiet {
  local age deadline
  if [ "$FORCE" -eq 1 ]; then
    log "--force: skipping the quiet check"
    return 0
  fi
  deadline=$(( SECONDS + WAIT_SECONDS ))
  while :; do
    age=$(image_age)
    if [ "$age" -ge "$QUIET_SECONDS" ]; then
      log "the car has not written for ${age}s - safe to take the drive"
      return 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "the car wrote ${age}s ago; still not quiet after ${WAIT_SECONDS}s - skipping this run"
      return 1
    fi
    log "the car wrote ${age}s ago; waiting up to ${WAIT_SECONDS}s for a quiet window"
    sleep 10
  done
}

# ---------------------------------------------------------------------------
# Dry run: show what the retention window would remove, without touching the
# gadget or mounting anything read-write.
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
  if [ "$DELETE_AFTER_UPLOAD" != "1" ]; then
    log "XPENG_DELETE_AFTER_UPLOAD=$DELETE_AFTER_UPLOAD - deletion is disabled"
    exit 0
  fi
  [ -f "$IMAGE" ] || { log "STOP: no image at $IMAGE"; exit 1; }
  [ -r "$INDEX" ] || { log "STOP: no archive index at $INDEX"; exit 0; }
  CUTOFF=$(( $(date +%s) - RETENTION_DAYS * 86400 ))
  VIEW=""
  DRY_MOUNTED=0
  DRY_LOOP=""
  if mountpoint -q "$CAM_MOUNT" 2>/dev/null; then
    VIEW="$CAM_MOUNT"
  else
    mkdir -p "$MOUNT"
    DRY_LOOP=$(losetup -fP -r --show "$IMAGE")
    PART="${DRY_LOOP}p1"
    [ -b "$PART" ] || PART="${DRY_LOOP}1"
    mount -o ro "$PART" "$MOUNT"
    DRY_MOUNTED=1
    VIEW="$MOUNT"
  fi
  TMPFILE=$(mktemp)
  trap 'if [ "$DRY_MOUNTED" -eq 1 ]; then umount "$MOUNT" 2>/dev/null || true; fi; if [ -n "$DRY_LOOP" ]; then losetup -d "$DRY_LOOP" 2>/dev/null || true; fi; rm -f "$TMPFILE"' EXIT
  collect_candidates "$VIEW" "$TMPFILE"
  count=$(wc -l < "$TMPFILE" | tr -d ' ')
  log "dry run: $count clip(s) in the archive index are older than ${RETENTION_DAYS} day(s) and still on the drive"
  sed 's/^/  /' "$TMPFILE" >&2
  exit 0
fi

# ---------------------------------------------------------------------------
# Real run.
# ---------------------------------------------------------------------------
if [ ! -f "$IMAGE" ]; then
  log "STOP: no image at $IMAGE"
  exit 1
fi
if [ "$DELETE_AFTER_UPLOAD" != "1" ]; then
  log "XPENG_DELETE_AFTER_UPLOAD=$DELETE_AFTER_UPLOAD - deletion is disabled"
  write_status skipped 0 0 0
  exit 0
fi
if [ ! -r "$INDEX" ] || [ ! -s "$INDEX" ]; then
  log "no archive index at $INDEX - nothing is provably archived, deleting nothing"
  write_status skipped 0 0 0
  exit 0
fi
if ! wait_for_quiet; then
  write_status skipped 0 0 0
  exit 0
fi

STOPPED_LOOP=0
STOPPED_CAM=0
STOPPED_GADGET=0
MOUNTED=0
LOOPDEV=""
TMPFILE=""

# shellcheck disable=SC2329  # invoked via trap
function restore {
  local rc=$?
  trap - EXIT INT TERM
  local ok=1
  if [ "$MOUNTED" -eq 1 ]; then
    sync || true
    if umount "$MOUNT"; then
      MOUNTED=0
    else
      log "ERROR: $MOUNT is still mounted; NOT restarting the gadget (two writers would corrupt the FAT)"
      log "       finish by hand: umount $MOUNT; losetup -d ${LOOPDEV:-<loop>}; systemctl start $GADGET_UNIT"
      ok=0
    fi
  fi
  if [ -n "$LOOPDEV" ] && [ "$MOUNTED" -eq 0 ]; then
    losetup -d "$LOOPDEV" 2>/dev/null || true
    LOOPDEV=""
  fi
  if [ "$ok" -eq 1 ]; then
    if [ "$STOPPED_GADGET" -eq 1 ]; then
      if ! "$SYSTEMCTL" start "$GADGET_UNIT"; then
        log "ERROR: $GADGET_UNIT did not restart - run: systemctl start $GADGET_UNIT"
        rc=1
      fi
      STOPPED_GADGET=0
    fi
    if [ "$STOPPED_CAM" -eq 1 ]; then
      if ! "$SYSTEMCTL" start "$CAM_UNIT"; then
        log "ERROR: $CAM_UNIT did not restart - run: systemctl start $CAM_UNIT"
        rc=1
      fi
      STOPPED_CAM=0
    fi
    if [ "$STOPPED_LOOP" -eq 1 ]; then
      if ! "$SYSTEMCTL" start "$LOOP_UNIT"; then
        log "ERROR: $LOOP_UNIT did not restart - run: systemctl start $LOOP_UNIT"
        rc=1
      fi
      STOPPED_LOOP=0
    fi
  fi
  if [ -n "$TMPFILE" ]; then
    rm -f "$TMPFILE"
  fi
  exit "$rc"
}
trap restore EXIT INT TERM

log "scheduled cleanup: window ${RETENTION_DAYS} day(s), quiet ${QUIET_SECONDS}s"

if "$SYSTEMCTL" is-active --quiet "$LOOP_UNIT"; then
  "$SYSTEMCTL" stop "$LOOP_UNIT"
  STOPPED_LOOP=1
fi
if "$SYSTEMCTL" is-active --quiet "$CAM_UNIT"; then
  "$SYSTEMCTL" stop "$CAM_UNIT"
  STOPPED_CAM=1
fi
if "$SYSTEMCTL" is-active --quiet "$GADGET_UNIT"; then
  "$SYSTEMCTL" stop "$GADGET_UNIT"
  STOPPED_GADGET=1
fi
if mountpoint -q "$CAM_MOUNT" 2>/dev/null; then
  log "STOP: $CAM_MOUNT is still mounted after stopping $CAM_UNIT"
  exit 1
fi

if [ -x "$FSCK" ]; then
  "$FSCK"
fi

mkdir -p "$MOUNT"
LOOPDEV=$(losetup -fP --show "$IMAGE")
PART="${LOOPDEV}p1"
[ -b "$PART" ] || PART="${LOOPDEV}1"
mount -o rw,flush "$PART" "$MOUNT"
MOUNTED=1

CUTOFF=$(( $(date +%s) - RETENTION_DAYS * 86400 ))
TMPFILE=$(mktemp)
collect_candidates "$MOUNT" "$TMPFILE"
eligible=$(wc -l < "$TMPFILE" | tr -d ' ')
deleted=0
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  if rm -f "$MOUNT/$rel"; then
    deleted=$(( deleted + 1 ))
  else
    log "could not delete $rel"
  fi
done < "$TMPFILE"
sync || true
kept=$(( eligible - deleted ))
log "deleted $deleted of $eligible eligible clip(s) older than ${RETENTION_DAYS} day(s); $kept could not be removed"
write_status "done" "$deleted" "$eligible" "$kept"
exit 0
