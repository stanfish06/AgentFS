#!/usr/bin/env bash
# Build one OCI root and a disposable Firecracker disk from the same pinned tools.
set -euo pipefail
[[ $PWD == /repo && $EUID == 0 && -e /job/command && -c /dev/kvm ]] || {
  echo "Run make checks-guests on a host with nested KVM" >&2
  exit 1
}
root=/xfs/guest-root
mkdir "$root"
mkdir -p "$root"/{bin,dev,etc,nix/store,proc,run,sys,workspace,baseline}
mkdir -m 1777 "$root/tmp"
printf 'root:x:0:0:root:/root:/bin/sh\nagent:x:1000:1000:agent:/tmp:/bin/sh\n' >"$root/etc/passwd"
printf 'root:x:0:\nagent:x:1000:\n' >"$root/etc/group"
echo "Assembling guest files"
while read -r dependency; do
  cp -a "$dependency" "$root/nix/store/"
done <"$AGENTFS_GUEST_CLOSURE"
ln -s "$(command -v bash)" "$root/bin/sh"
install -m 755 zig-out/bin/viewfs "$root/bin/"
install -m 644 bench/guest.py "$root/guest.py"
{
  printf '#!/bin/sh\nset -eu\nexport PATH=%q\n' "$AGENTFS_GUEST_PATH"
  cat <<'INIT'
export HOME=/tmp LANG=C PYTHONDONTWRITEBYTECODE=1
if [[ $$ == 1 && $# == 0 ]]; then
  mount -t devtmpfs devtmpfs /dev
  mount -t proc proc /proc
  mount -t sysfs sysfs /sys
  mount -t tmpfs tmpfs /run
  mount -t tmpfs -o mode=1777 tmpfs /tmp
  set -- firecracker
fi
[[ -c /dev/fuse ]] || mknod /dev/fuse c 10 229
exec python3 -u /guest.py "$@"
INIT
} >"$root/init"
chmod 755 "$root/init"
# Leave room for the inode table and directory blocks on the disposable system disk.
size=$(du -sm "$root" | cut -f1)
echo "Guest tree ${size} MiB"
truncate -s "$((size * 2 + 128))M" /xfs/guest.ext4
mkfs.ext4 -q -d "$root" -L agentfs-test /xfs/guest.ext4
