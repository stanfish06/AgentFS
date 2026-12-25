#!/usr/bin/env bash
# Create, mount and remove the btrfs volume the benchmark runs on.
# The volume is a sparse image file, so it takes only the space its data needs.
# Only mounting, unmounting and the first chown use sudo.
set -euo pipefail

# --- options, override from the environment ---
VOLUME_DIR="${VOLUME_DIR:-$(cd "$(dirname "$0")/.." && pwd)/.volume}"
VOLUME_SIZE="${VOLUME_SIZE:-80G}" # upper limit of the sparse image
COMPRESS="${COMPRESS:-zstd:1}"    # btrfs compress= mount option

IMAGE="$VOLUME_DIR/store.img"
MOUNT="$VOLUME_DIR/mnt"
# user_subvol_rm_allowed lets the owner delete snapshots without root
OPTIONS="noatime,compress=$COMPRESS,user_subvol_rm_allowed"

die() {
  echo "volume: $*" >&2
  exit 1
}

mounted() { mountpoint -q "$MOUNT"; }

# sudo resets PATH, so pass the absolute path of each tool
as_root() {
  local tool
  tool="$(command -v "$1")" || die "$1 not found; run inside 'nix develop'"
  shift
  sudo "$tool" "$@"
}

up() {
  mounted && {
    echo "volume: already mounted at $MOUNT"
    return
  }
  mkdir -p "$MOUNT"
  if [[ ! -e "$IMAGE" ]]; then
    # Format under another name, so an interrupted run leaves no broken image behind
    truncate -s "$VOLUME_SIZE" "$IMAGE.new"
    mkfs.btrfs -q -f -L agentfs "$IMAGE.new"
    mv "$IMAGE.new" "$IMAGE"
  fi
  # direct-io keeps the host from caching every block a second time
  local loop
  loop="$(as_root losetup --find --show --direct-io=on "$IMAGE")"
  if ! as_root mount -t btrfs -o "$OPTIONS" "$loop" "$MOUNT"; then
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
  loop="$(findmnt -n -o SOURCE "$MOUNT")"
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
