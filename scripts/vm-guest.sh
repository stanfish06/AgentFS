#!/usr/bin/env bash
# Runs inside the VM: mount the blank disk as on a real host, then run the command.
set -euo pipefail

modprobe -a btrfs overlay loop
disk="$(lsblk -dnpo NAME,TYPE,FSTYPE | awk '$2 == "disk" && $3 == "" { print $1; exit }')"
mkdir -p /store
mkfs.btrfs -q -L agentfs "$disk"
mount -t btrfs -o noatime,compress=zstd:1,user_subvol_rm_allowed "$disk" /store
chown dev:users /store

export AGENTFS_VOLUME=/store
cd /repo
user="$(cat /repo/.vm/user)"
# runuser keeps the environment, so HOME has to follow the user
HOME="$(getent passwd "$user" | cut -d: -f6)"
export HOME
runuser -u "$user" -- bash /repo/.vm/command >/repo/.vm/output.log 2>&1
