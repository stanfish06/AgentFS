#!/usr/bin/env bash
# Exercise the host volume commands in a new checkout directory on the test disk.
set -euo pipefail
[[ $PWD == /repo && -f /job/command && -b /dev/disk/by-id/virtio-agentfs-xfs ]] || exit 2
work="$(mktemp -d /xfs/volumes-XXXXXXXX)"
mkdir "$work/scripts"
cp Makefile "$work/"
cp scripts/volume.sh "$work/scripts/"
cd "$work"
unset VOLUME_DIR AGENTFS_VOLUME
export VOLUME_SIZE=1G
for fs in btrfs xfs; do
  make volume STORE_FS="$fs"
  make volume-status STORE_FS="$fs"
done
# A mismatched override must not unmount the other volume.
if make volume-down STORE_FS=xfs VOLUME_DIR="$PWD/.volume" >/job/wrong-mount.log 2>&1; then
  exit 1
fi
mountpoint -q .volume/mnt
# Both images must remain independently mountable, including after a remount.
for fs in btrfs xfs; do
  mount=.volume/mnt
  if [[ "$fs" == xfs ]]; then mount=.volume/xfs/mnt; fi
  [[ "$(stat -f -c %T "$mount")" == "$fs" ]]
  printf '%s\n' "$fs" >"$mount/original"
  cp --reflink=always "$mount/original" "$mount/clone"
  echo changed >"$mount/clone"
  make volume-down STORE_FS="$fs"
  if mountpoint -q "$mount"; then exit 1; fi
  make volume STORE_FS="$fs"
  make volume STORE_FS="$fs"
  [[ "$(cat "$mount/original")" == "$fs" && "$(cat "$mount/clone")" == changed ]]
  make volume-down STORE_FS="$fs"
  echo "$fs image retained its files"
done
