#!/bin/bash -eu
#
# xpeng-fsck.sh - repair a dirty FAT on the car's drive image before the gadget
# binds. A dirty volume is silently ignored by the car (zero clips, no error),
# and an unannounced power cut in the car leaves it dirty. Run as root from
# xpeng-fsck.service, which is ordered before xpeng-gadget.service.
#
# The image must not be mounted or presented: the unit ordering guarantees
# that, and the mountpoint check below refuses if it was started out of order.

IMAGE="${XPENG_GADGET_IMAGE:-/backingfiles/cam_disk.bin}"
MNT="${CAM_MOUNT:-/mnt/cam}"

function log { echo "xpeng-fsck: $*" >&2; }

[ -e "$IMAGE" ] || { log "no image at $IMAGE"; exit 0; }
if mountpoint -q "$MNT" 2>/dev/null; then
  log "refusing: $MNT is mounted - stop xpeng-cam first"
  exit 1
fi

loop=$(losetup -f --show -P "$IMAGE") || { log "losetup failed"; exit 1; }
function cleanup { losetup -d "$loop" 2>/dev/null || true; }
trap cleanup EXIT
part="${loop}p1"
[ -b "$part" ] || part="${loop}1"
[ -b "$part" ] || { log "no partition on $loop"; exit 1; }

set +e
fsck.fat -a "$part"
rc=$?
set -e
case "$rc" in
  0) log "clean" ;;
  1) log "repaired" ;;
  *) log "fsck.fat exited $rc"; exit "$rc" ;;
esac
