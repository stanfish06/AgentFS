# src

The kernel layer: btrfs subvolumes, snapshots and mounts through direct system calls. The daemon will be built on it. Read `docs/architecture.md` (Storage, Failure handling) and records D7 to D10 in `docs/design.md`.

## Layout

- `src/btrfs.zig`: create, snapshot and delete subvolumes, switch them between writable and read-only.
- `src/mount.zig`: overlay and bind mounts. Overlays are only used by the benchmark.
- `src/sys.zig`: maps errno values to errors, opens folders, splits paths.
- `src/kernel_headers.h`: headers the tests compare our structs with.

## Rules

- Call the kernel directly; do not start `btrfs` or `mount` as a process (D7).
- Before using a system call wrapper from `std.os.linux`, compare its arguments with the kernel's (D7).
- Structs passed to the kernel are `extern struct` with a test against `src/kernel_headers.h`.
- An operation of several steps undoes the finished ones with `errdefer` (D7).
