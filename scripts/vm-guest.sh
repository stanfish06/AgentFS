#!/usr/bin/env bash
# Runs in nix/vm.nix. Refuse any device outside the two blank, serial-numbered disks.
set -euo pipefail

modprobe -a btrfs xfs overlay loop dm_thin_pool
udevadm settle
for fs in btrfs xfs; do
  disk="/dev/disk/by-id/virtio-agentfs-$fs"
  [[ -b "$disk" ]] || {
    echo "Missing test device $disk" >&2; exit 1
  }
  signatures="$(wipefs --noheadings --output TYPE "$disk")"
  if [[ -n "$signatures" ]]; then
    echo "Test disk $disk already contains data" >&2
    exit 1
  fi
done
mkdir -p /store /xfs
mkfs.btrfs -q -L agentfs /dev/disk/by-id/virtio-agentfs-btrfs
mount -t btrfs -o noatime,compress=zstd:1,user_subvol_rm_allowed /dev/disk/by-id/virtio-agentfs-btrfs /store
mkfs.xfs -q -m reflink=1 /dev/disk/by-id/virtio-agentfs-xfs
mount -t xfs -o noatime /dev/disk/by-id/virtio-agentfs-xfs /xfs
chown dev:users /store /xfs

export AGENTFS_VOLUME=/store
cd /repo
user="$(cat /job/user)"
# runuser keeps the environment, so HOME has to follow the user
HOME="$(getent passwd "$user" | cut -d: -f6)"
export HOME
runuser -u "$user" -- bash /job/command >/job/output.log 2>&1
