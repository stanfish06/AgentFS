# One live view for host tools, Kata and Firecracker

Use the [file service](fileapi-usage.md) for application requests between builds. Mount a view when software needs paths, descriptors and locks (D23). The host owns the project tree. The guest needs a kernel, a disposable root and the `viewfs` helper.

## Endpoints

Build with `make build`. Run one foreground broker per view. Its first argument is the live directory reported by `agentfs views`, owned by a non-root user. Start as that owner or let root open the directory and drop privileges per connection. Place the sockets in a private host directory outside the view. Keep the privileged management socket separate.

For example, a host launcher can start these processes in separate terminals. Set `view` to the full host path and `cid` to QEMU’s assigned guest CID. The test launches everything inside a disposable machine.

```bash
run=/run/agentfs/demo
port=4520
install -d -m 0700 "$run"
zig-out/bin/viewfs serve "$view" "unix:$run/view.sock" \
  "vsock:$cid:$port" "unix:$run/fc.sock_$port"
```

| Client | Connection |
| --- | --- |
| Host | Run `zig-out/bin/viewfs mount /mnt/project unix:/run/agentfs/demo/view.sock` in a separate process. The mountpoint must exist. |
| Kata with QEMU | A kernel vsock connection comes from the CID assigned by the runtime. Multiple allowed CIDs can share the same broker port. |
| Kata with Cloud Hypervisor | Read the vsock path assigned to this sandbox by [Kata](https://github.com/kata-containers/kata-containers/blob/3.32.0/src/runtime/virtcontainers/clh.go#L1651-L1656). For a path ending in `clh.sock`, pass `unix:/full/path/to/clh.sock_4520` to the broker. [Cloud Hypervisor](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/vsock.md) appends the destination port for guest connections. |
| Standalone Firecracker | Set the VMM’s `vsock.uds_path` to `/run/agentfs/demo/fc.sock`. The [Firecracker vsock bridge](https://github.com/firecracker-microvm/firecracker/blob/main/docs/vsock.md) connects to the host socket with suffix `_4520`. Use a separate base path per VMM. |

In each guest run `/bin/viewfs mount /workspace vsock:2:4520` as the trusted mount helper. Keep it running while the agent works. The guest kernel needs FUSE and virtio-vsock. The helper needs `/dev/fuse` and permission to mount. Run project commands as the view owner after the mount appears. The test uses UID 1000. A guest never needs access to the backing disk or the daemon socket.

Protect the Unix sockets and control which runtime gets each allowed CID. Stop the listener before reusing an identity for another workspace. A broker can accept up to 64 simultaneous sessions. Each worker uses host credentials fixed by the view, irrespective of the UID in a request. The wire format is the little-endian Linux FUSE ABI with 128 KiB data requests.

## Shared access

- Publish a replacement with rename. An existing open descriptor still reads the old inode. Reopen after notification or poll for changes. Remote edits have no guaranteed local inotify event.
- Coordinate same-file updates. Exclusive create and advisory locks work across the tested broker mounts. A final rename can overwrite another editor’s save. Direct writers do not acquire the [file service’s revision lock](fileapi-usage.md#requests).
- End the mount session when a VM dies. The kernel drops its advisory locks. A Git lockfile is a directory entry. Check that its writer really stopped and inspect the repository before removing a stale lock. A new VM opens a new session.
- Before checkpoint, branch, rebase or merge, stop all writers outside registered host cgroups and wait for outstanding I/O. Do the same before moving or retiring exported paths. Only attached host cgroups participate in the daemon’s freezer (D10). Restore into a fresh view and remount there.
- Include background jobs in this pause. Git can continue repacking after the last commit returns. Run Git with [`-c maintenance.autoDetach=false`](https://git-scm.com/docs/git-config) to keep automatic maintenance in the foreground. Drain separately scheduled jobs too. A repack can remove objects during an XFS checkpoint walk.

## Verification

Run inside `nix develop` after `make setup` on an x86-64 host with nested KVM enabled.

```bash
make guest-preflight
make checks-viewfs
for vmm in qemu clh; do
  for fs in btrfs xfs; do
    make checks-guests KATA_VMM="$vmm" GUEST_FS="$fs"
    make compare-guests KATA_VMM="$vmm" GUEST_FS="$fs"
  done
done
```

`make checks-viewfs` uses three local FUSE mounts. The guest targets build a temporary OCI root and read-only ext4 system image from the pinned Nix tools. An outer VM starts containerd, Kata and standalone Firecracker. The default is QEMU on Btrfs. Set `KATA_VMM=clh` for Cloud Hypervisor or `GUEST_FS=xfs` for an XFS workspace. Check `.vm/runs/` for per-process logs.

The integration test writes through the Unix API before guest boot. A host process and two guest processes race for one filename. They test rename, reopen, POSIX locks, `flock` and the Git index. Both VMs read a live API edit. Kata commits it and Firecracker commits another edit. The API must reject a stale retry. The guests build and test, then the host kills Firecracker while it holds locks and boots a replacement. After all clients stop, the daemon captures and restores the project. Both commits must survive, Git must pass `fsck` and `target` must be empty.

`make compare-guests` checks the native Kata mount against host locks separately. A result of `acquired` means both sides held an exclusive lock at the same time. It then measures host access, the host broker mount, native Kata virtio-fs and both guest broker mounts. Set `SAMPLES` from 1 to 1,000. Raw latencies and the native lock probe are in `bench/results/*-guests.json`.
