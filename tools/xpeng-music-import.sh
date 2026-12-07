#!/bin/bash -eu
#
# xpeng-music-import.sh - copy staged music into the car's emulated MUSIC volume.
#
#   sudo xpeng-music-import.sh [options]
#
# The music volume is not a directory. It is a FAT32 image
# (/backingfiles/music_disk.bin) that the USB gadget hands to the head unit as
# LUN 1, and nothing in the archiver mounts it - so there is no path to sftp
# into. Upload first, then import:
#
#   sftp stevelea@<board>        # albums in /srv/music-staging (also at
#                                # ~/music-staging for that user)
#   sudo xpeng-music-import --dry-run # see what would land where
#   sudo xpeng-music-import           # import
#
# The gadget is stopped for the copy. That is not optional: the gadget and a
# loop mount both go through the page cache of the same file (what makes the
# read-only cam mount see live car writes), so a read-write FAT mount next to a
# bound gadget gives the volume two writers - the head unit writes folders, and
# the recorder is on the other LUN.
#
# Options:
#   --source DIR      staging directory (default /srv/music-staging)
#   --dest SUBDIR     folder inside the volume (default Music)
#   --dry-run         mount read-only, show the rsync plan, change nothing
#   --force           skip the "is the car writing?" wait (last resort)
#   --keep-gadget     never touch the gadget (no host attached, or testing)
#   -h, --help
#
# Environment: XPENG_MUSIC_IMAGE, XPENG_MUSIC_MOUNT, XPENG_GADGET_UNIT,
#              XPENG_CAM_IMAGE (recorder LUN, for the idle signal),
#              XPENG_MUSIC_IDLE_TIMEOUT (default 60),
#              XPENG_MUSIC_QUIET_SECONDS (default 30)
#
# Exit: 0 imported or nothing to do; 1 refused or failed.

SRC="${XPENG_MUSIC_SOURCE:-/srv/music-staging}"
DEST_SUBDIR="${XPENG_MUSIC_DEST:-Music}"
IMAGE="${XPENG_MUSIC_IMAGE:-/backingfiles/music_disk.bin}"
MNT="${XPENG_MUSIC_MOUNT:-/mnt/music}"
UNIT="${XPENG_GADGET_UNIT:-xpeng-gadget.service}"
IDLE_TIMEOUT="${XPENG_MUSIC_IDLE_TIMEOUT:-60}"
# The recorder's LUN; only used as the "is the car writing?" signal.
CAM_IMAGE="${XPENG_CAM_IMAGE:-/backingfiles/cam_disk.bin}"
QUIET_SECONDS="${XPENG_MUSIC_QUIET_SECONDS:-30}"

dry_run=0
force=0
keep_gadget=0

function log () {
  echo "xpeng-music-import: $*" >&2
}

function usage () {
  cat >&2 <<'EOF'
usage: xpeng-music-import [--source DIR] [--dest SUBDIR] [--dry-run]
                          [--force] [--keep-gadget]
EOF
  exit 2
}

# waitforidle cannot answer this: its state machine only reaches "idle" after
# seeing a write burst, so a parked car or an unplugged cable makes it time out
# and report busy. Here the quiet case must pass immediately.
#
# Two signals, because the boards differ: /proc/<pid>/io when the kernel has
# CONFIG_TASK_IO_ACCOUNTING (Raspberry Pi), and otherwise the drive image's
# mtime, which only moves when the recorder writes through the gadget (the A5E
# vendor kernel has no per-process I/O accounting - /proc/1/io does not exist).
function cam_image_age () {
  local m
  [ -f "$CAM_IMAGE" ] || return 0
  m=$(stat -c %Y "$CAM_IMAGE" 2>/dev/null) || return 0
  echo $(( $(date +%s) - m ))
}

function gadget_is_writing () {
  local pid a b age
  pid=$(pgrep -x file-storage | head -n 1) || true
  [ -n "$pid" ] || return 1
  if [ ! -f "$CAM_IMAGE" ]; then
    # No recorder LUN at all: nothing can be writing to it.
    return 1
  fi
  if [ -r "/proc/$pid/io" ]; then
    a=$(awk '/^write_bytes/ { print $2 }' "/proc/$pid/io" 2>/dev/null || true)
    [ -n "$a" ] || return 0
    sleep 3
    b=$(awk '/^write_bytes/ { print $2 }' "/proc/$pid/io" 2>/dev/null || true)
    [ -n "$b" ] || return 0
    [ $(( b - a )) -gt 524288 ]
    return
  fi
  age=$(cam_image_age)
  if [ -z "$age" ]; then
    log "WARNING: no /proc/$pid/io and no mtime on $CAM_IMAGE - assuming the car is writing"
    return 0
  fi
  last_age="$age"
  [ "$age" -lt "$QUIET_SECONDS" ]
}

function wait_for_car_idle () {
  local deadline=$(( SECONDS + IDLE_TIMEOUT ))
  last_age=""
  if ! gadget_is_writing; then
    if [ -n "$last_age" ]; then
      log "the car has not written to the drive for ${last_age}s - safe to take the volume"
    else
      log "the car is not writing - safe to take the volume"
    fi
    return 0
  fi
  log "the car is writing to the drive; waiting up to ${IDLE_TIMEOUT}s for a gap"
  while [ "$SECONDS" -lt "$deadline" ]; do
    if ! gadget_is_writing; then
      log "the car stopped writing - safe to take the volume"
      return 0
    fi
  done
  return 1
}

MOUNTED=0
LOOP=""
GADGET_STOPPED=0

function hand_back () {
  local rc=$?
  trap - EXIT INT TERM
  if [ "$MOUNTED" -eq 1 ]; then
    sync || true
    for _ in 1 2 3; do
      umount "$MNT" && { MOUNTED=0; break; }
      sleep 1
    done
    if [ "$MOUNTED" -eq 1 ]; then
      log "ERROR: $MNT is still mounted; NOT restarting $UNIT (two writers would corrupt the FAT)"
      log "       finish by hand: umount $MNT; losetup -d $LOOP; systemctl start $UNIT"
      if [ -n "$LOOP" ]; then
        losetup -d "$LOOP" 2>/dev/null || true
        LOOP=""
      fi
      GADGET_STOPPED=0
      exit 1
    fi
  fi
  if [ -n "$LOOP" ]; then
    losetup -d "$LOOP" 2>/dev/null || true
    LOOP=""
  fi
  if [ "$GADGET_STOPPED" -eq 1 ]; then
    log "returning the drive to the car ($UNIT)"
    if ! systemctl start "$UNIT"; then
      log "ERROR: $UNIT did not restart - run: systemctl start $UNIT"
      rc=1
    fi
    GADGET_STOPPED=0
  fi
  exit "$rc"
}
trap hand_back EXIT INT TERM

while [ $# -gt 0 ]; do
  case "$1" in
    --source)
      SRC="${2:-}"
      [ -n "$SRC" ] || usage
      shift 2
      ;;
    --dest)
      DEST_SUBDIR="${2:-}"
      [ -n "$DEST_SUBDIR" ] || usage
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    --force)
      force=1
      shift
      ;;
    --keep-gadget)
      keep_gadget=1
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      log "unknown argument: $1"
      usage
      ;;
  esac
done

case "$DEST_SUBDIR" in
  ""|/*|*..*)
    log "STOP: --dest must be a relative folder name"
    exit 1
    ;;
esac

if [ "$(id -u)" -ne 0 ]; then
  log "STOP: run as root"
  exit 1
fi
if [ ! -f "$IMAGE" ]; then
  log "STOP: no music image at $IMAGE - create one first (doc/A5E.md, two-drive section)"
  exit 1
fi
if mountpoint -q "$MNT"; then
  log "STOP: $MNT is already mounted"
  exit 1
fi

mkdir -p "$SRC"
staged=$(find "$SRC" -type f ! -name '._*' | wc -l | tr -d ' ')
if [ "$staged" -eq 0 ]; then
  log "nothing staged in $SRC - sftp albums there, then run again"
  exit 0
fi

log "source: $SRC ($staged file(s))"
log "target: $IMAGE -> $MNT/$DEST_SUBDIR"

if [ "$dry_run" -eq 0 ] && [ "$keep_gadget" -eq 0 ]; then
  if systemctl is-active --quiet "$UNIT"; then
    if [ "$force" -eq 0 ]; then
      if ! wait_for_car_idle; then
        log "STOP: the car kept writing for ${IDLE_TIMEOUT}s (last write ${last_age:-?}s ago)"
        log "      park it (or power the board from a charger with the car unplugged) and retry,"
        log "      or accept a dirty-FAT risk with --force"
        exit 1
      fi
    else
      log "--force: skipping the idle check"
    fi
    log "stopping $UNIT - the drive is away until the copy is flushed (a minute for ~1 GB)"
    systemctl stop "$UNIT"
    GADGET_STOPPED=1
  else
    log "$UNIT is not active; nothing to stop"
  fi
elif [ "$keep_gadget" -eq 1 ]; then
  log "--keep-gadget: leaving $UNIT alone"
fi

if [ "$dry_run" -eq 1 ]; then
  LOOP=$(losetup -fP -r --show "$IMAGE")
else
  LOOP=$(losetup -fP --show "$IMAGE")
fi
PART="${LOOP}p1"
if [ ! -b "$PART" ]; then
  PART="${LOOP}1"
fi

mkdir -p "$MNT"
if [ "$dry_run" -eq 1 ]; then
  mount -o ro "$PART" "$MNT" || { log "could not mount $PART read-only"; exit 1; }
else
  mount -o rw,flush "$PART" "$MNT" || { log "could not mount $PART read-write"; exit 1; }
fi
MOUNTED=1

DEST="$MNT/$DEST_SUBDIR"
if [ "$dry_run" -eq 0 ]; then
  mkdir -p "$DEST"
  need_kb=$(du -sk "$SRC" | awk '{print $1}')
  avail_kb=$(df -Pk "$MNT" | awk 'NR==2 {print $4}')
  if [ "$need_kb" -ge "$avail_kb" ]; then
    log "STOP: $SRC needs ${need_kb} KiB but the volume has only ${avail_kb} KiB free"
    exit 1
  fi
fi

# $RECYCLE.BIN is a literal Windows folder name, not a shell variable.
# shellcheck disable=SC2016
RSYNC=(rsync -a --modify-window=1 --no-perms --no-owner --no-group --stats
  --exclude='._*' --exclude='.DS_Store' --exclude='.Spotlight-V100'
  --exclude='.fseventsd' --exclude='.Trashes' --exclude='.TemporaryItems'
  --exclude='desktop.ini' --exclude='System Volume Information' --exclude='$RECYCLE.BIN')

if [ "$dry_run" -eq 1 ]; then
  log "dry run: nothing will be written"
  "${RSYNC[@]}" -n -i "$SRC/" "$DEST/" 2>&1 | sed 's/^/  /' >&2
else
  "${RSYNC[@]}" "$SRC/" "$DEST/" 2>&1 | sed 's/^/  /' >&2
fi

count=$(find "$DEST" -type f | wc -l | tr -d ' ')
used_kb=$(df -Pk "$MNT" | awk 'NR==2 {print $3}')
if [ "$dry_run" -eq 1 ]; then
  log "dry run: $count file(s) are in $DEST_SUBDIR now, ${used_kb} KiB used - nothing written"
else
  log "imported: $count file(s) in $DEST_SUBDIR, ${used_kb} KiB used"
fi
