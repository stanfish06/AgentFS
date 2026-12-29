#!/usr/bin/env bash
# Create, mount and remove one development volume.
# The volume is a sparse image file, so it takes only the space its data needs.
# Only mounting, unmounting and the first chown use sudo.
set -euo pipefail

# --- options, override from the environment ---
STORE_FS="${STORE_FS:-btrfs}"
BASE="$(cd "$(dirname "$0")/.." && pwd)/.volume"
VOLUME_SIZE="${VOLUME_SIZE:-80G}" # upper limit of the sparse image
COMPRESS="${COMPRESS:-zstd:1}"    # btrfs compress= mount option

die() {
  echo "volume: $*" >&2
  exit 1
}

case "$STORE_FS" in
btrfs)
  # user_subvol_rm_allowed lets the owner delete snapshots without root
  OPTIONS="noatime,compress=$COMPRESS,user_subvol_rm_allowed"
  FORMAT=(mkfs.btrfs -q -f -L agentfs)
  ;;
xfs)
  BASE+=/xfs
  OPTIONS=noatime
  FORMAT=(mkfs.xfs -q -K -m reflink=1 -L agentfs)
  ;;
*) die "STORE_FS must be btrfs or xfs" ;;
esac
VOLUME_DIR="${VOLUME_DIR:-$BASE}"
IMAGE="$VOLUME_DIR/store.img"
MOUNT="$VOLUME_DIR/mnt"

mounted() { mountpoint -q "$MOUNT"; }

# sudo resets PATH, so pass the absolute path of each tool
as_root() {
  local tool
  tool="$(command -v "$1")" || die "$1 not found; run inside 'nix develop'"
  shift
  sudo "$tool" "$@"
}

check_mount() {
  local source backing
  [[ "$(findmnt -n -o FSTYPE --mountpoint "$MOUNT")" == "$STORE_FS" ]] || die "unexpected filesystem at $MOUNT"
  source="$(findmnt -n -o SOURCE --nofsroot --mountpoint "$MOUNT")"
  [[ "$source" =~ ^/dev/loop[0-9]+$ ]] || die "not a loop device: $source"
  backing="$(as_root losetup --list --noheadings --output BACK-FILE "$source")"
  [[ "$backing" -ef "$IMAGE" ]] || die "mount at $MOUNT does not use $IMAGE"
  printf '%s\n' "$source"
}

up() {
  mounted && {
    check_mount >/dev/null
    echo "volume: already mounted at $MOUNT"
    return
  }
  mkdir -p "$MOUNT"
  if [[ ! -e "$IMAGE" ]]; then
    # Format under another name, so an interrupted run leaves no broken image behind
    creating="$(mktemp "$VOLUME_DIR/.store-XXXXXXXX")"
    trap 'rm -f -- "$creating"' EXIT
    truncate -s "$VOLUME_SIZE" "$creating"
    "${FORMAT[@]}" "$creating"
    ln "$creating" "$IMAGE"
  fi
  [[ -f "$IMAGE" && ! -L "$IMAGE" ]] || die "expected a regular image at $IMAGE"
  # direct-io keeps the host from caching every block a second time
  local loop
  loop="$(as_root losetup --find --show --direct-io=on "$IMAGE")"
  if ! as_root mount -t "$STORE_FS" -o "$OPTIONS" "$loop" "$MOUNT"; then
    as_root losetup --detach "$loop"
    die "mount failed"
  fi
  [[ -O "$MOUNT" ]] || as_root chown "$(id -u):$(id -g)" "$MOUNT"
  echo "volume: mounted at $MOUNT"
}

down() {
  mounted || {
    echo "volume: not mounted"
    return
  }
  local loop
  loop="$(check_mount)"
  as_root umount "$MOUNT"
  as_root losetup --detach "$loop"
  echo "volume: unmounted, $IMAGE kept"
}

status() {
  if mounted; then
    findmnt "$MOUNT"
    df -h "$MOUNT"
  else
    echo "volume: not mounted"
  fi
  [[ ! -e "$IMAGE" ]] || du -h "$IMAGE"
}

remove() {
  mounted && die "still mounted; run 'make volume-down' first"
  [[ -e "$IMAGE" ]] || die "no image at $IMAGE"
  rm -i "$IMAGE"
}

case "${1:-}" in
up | down | status | remove) "$1" ;;
*) die "usage: volume.sh up|down|status|remove" ;;
esac
