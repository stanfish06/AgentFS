# One live view for host tools, Kata and Firecracker

Use the [file service](fileapi-usage.md) for application requests between builds. Mount a view when software needs paths, descriptors and locks (D23). The host owns the project tree. The guest needs a kernel, a disposable root and the `viewfs` helper.

For shared writers that use advisory locks, use the broker on both guests. Native Kata virtio-fs was faster for reads, but its locks [did not exclude the host in this configuration](#mount-measurements).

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

## Mount measurements

Across all four runs, Kata’s native virtio-fs mount observed rename, an old open descriptor and exclusive creation correctly. The guest also acquired both `lockf` and `flock` while the host held exclusive locks of the same types on that file. We used virtiofsd 1.14.0 with `cache=never`. Recheck these operations when changing the kernel, daemon or mount options. The separate `make checks-guests` test checks that the broker refuses a conflicting lock and releases locks after disconnection.

At `aa6cd5b`, a Linux 6.18.68 VM with eight CPUs and 12 GiB of memory ran Kata 3.32.0 alongside Firecracker 1.18.0 on the [storage test host](bench-comparison.md#project-measurements). Each group identifies the Kata VMM in that run. CLH means Cloud Hypervisor 55.0.0. Host rows run inside the outer VM. The two guests run under nested KVM. Host direct and Kata virtio-fs use a separate directory on the same disk. The other three paths use the broker on an AgentFS view.

Each path ran sequentially. Stat, open/read/close and write show p50 / p95 over 100 operations after warmup. Files are 4 KiB. Write creates a temporary file, syncs it and renames it. The [file API](fileapi-usage.md#local-request-latency) additionally syncs the directory. Git shows the median of ten `git --no-optional-locks status --porcelain -uno` calls on 64 staged files.

| Store | Kata VMM | Path | Stat, µs | Read, µs | Write, ms | Git, ms |
| --- | --- | --- | --- | --- | --- | --- |
| Btrfs | QEMU | Host direct | 4.6 / 6.9 | 10.2 / 17.3 | 1.601 / 1.838 | 4.37 |
| Btrfs | QEMU | Host FUSE | 144.4 / 237.6 | 374.3 / 552.3 | 2.562 / 2.894 | 19.07 |
| Btrfs | QEMU | Kata virtio-fs | 229.1 / 325.0 | 460.7 / 550.6 | 2.867 / 3.473 | 42.72 |
| Btrfs | QEMU | Kata vsock | 492.4 / 598.9 | 1128.4 / 1325.4 | 4.076 / 4.812 | 104.00 |
| Btrfs | QEMU | Firecracker vsock | 751.4 / 986.0 | 1928.7 / 2367.6 | 5.517 / 6.715 | 81.94 |
| Btrfs | CLH | Host direct | 4.5 / 6.2 | 9.8 / 15.9 | 1.644 / 1.840 | 4.23 |
| Btrfs | CLH | Host FUSE | 138.5 / 225.9 | 363.3 / 533.6 | 2.359 / 2.748 | 31.69 |
| Btrfs | CLH | Kata virtio-fs | 253.1 / 317.3 | 485.6 / 582.9 | 3.063 / 3.647 | 55.47 |
| Btrfs | CLH | Kata vsock | 522.7 / 606.3 | 1085.3 / 1257.5 | 3.973 / 4.747 | 73.62 |
| Btrfs | CLH | Firecracker vsock | 777.6 / 1018.7 | 2013.5 / 2446.2 | 5.657 / 6.605 | 80.48 |
| XFS | QEMU | Host direct | 5.7 / 9.8 | 13.2 / 21.7 | 1.202 / 1.719 | 4.41 |
| XFS | QEMU | Host FUSE | 130.4 / 198.2 | 351.5 / 550.9 | 1.809 / 2.331 | 32.42 |
| XFS | QEMU | Kata virtio-fs | 228.3 / 328.9 | 463.1 / 619.4 | 2.342 / 3.054 | 43.29 |
| XFS | QEMU | Kata vsock | 502.2 / 664.8 | 1141.5 / 1340.3 | 3.490 / 4.345 | 97.84 |
| XFS | QEMU | Firecracker vsock | 787.5 / 1006.7 | 2059.9 / 2398.2 | 5.061 / 6.193 | 85.07 |
| XFS | CLH | Host direct | 6.1 / 9.3 | 14.8 / 28.2 | 1.247 / 1.701 | 4.16 |
| XFS | CLH | Host FUSE | 133.9 / 226.2 | 352.6 / 575.6 | 1.872 / 2.340 | 31.72 |
| XFS | CLH | Kata virtio-fs | 230.3 / 336.5 | 453.5 / 598.3 | 2.215 / 2.827 | 55.84 |
| XFS | CLH | Kata vsock | 523.6 / 626.6 | 1102.9 / 1254.0 | 3.511 / 4.494 | 64.80 |
| XFS | CLH | Firecracker vsock | 670.6 / 830.9 | 1685.0 / 2444.5 | 4.350 / 5.337 | 80.60 |
