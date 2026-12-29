# Btrfs and XFS for parallel workspaces

Compare the two implementations of the daemon (D1) and the cost of placing copy-on-write at different layers. The workspace stores project and Git files. A build directory follows a live branch and stays out of a restored checkpoint (D9).

## Running

In `nix develop` after `make setup`, use KVM on an otherwise idle Linux host. No downloads of test projects or host filesystem mounts are needed.

```bash
make storage-vm
make compare-vm ARGS=--dm-thin
make compare-vm CONFIG=compare.toml ARGS=--dm-thin
```

The first comparison exercises every concurrency level with a small tree. The second runs two repeats, 144 trials in all. Omit `ARGS` to skip block snapshots. `ARGS=--plan` prints the selected trials. `ARGS=--dm-thin-only` and `ARGS=--controls-only` run subsets. Set `CONFIG` to a TOML file relative to `bench/`. See `bench/compare.toml` for sizes, repetitions and the free-space guard.

Each run gets a new directory under `bench/results/`. A trial enters `results.jsonl` only after verification and cleanup. Check for a completed `report.md` and a successful process exit. `run.log` has heartbeats and progress. `system.json` records the guest, mount options and backend order. The VM discards its disks when it exits.

## Workloads

| Workload | Full profile |
| --- | --- |
| Project | 1, 4, 8 or 16 agents, each in a separate view or sharing one. Each agent rewrites 20 files per step alongside 1,024 static files. Eight rounds run Git status, compile a C executable, check its output, commit and checkpoint. A shared index serializes commits. |
| Branch | Branch and restore a tree of 100,000 files of 4 KiB each. Check file count and isolation after a later write. |
| History | Eight agents share a small tree. At 0, 1,200, 4,800 and 5,000 retained checkpoints they run four bursts of eight requests. The first checkpoint must still restore. Only daemon backends have this workload. |

A project restore must return the early file versions, the expected Git commit count, a clean index and no build outputs. Git must pass `fsck`. These tests measure synchronized edit, build and checkpoint phases. They do not include VM boot or concurrent writes during capture.

## Interpreting the report

- Compare the two **daemon** rows for application latency. Checkpoint latency ends at the reply. The next request on that connection includes change-log processing. Burst throughput includes both. Each agent sends its own request even for one shared view.
- Raw Btrfs snapshots and XFS reflinks isolate storage costs. OverlayFS over XFS clones the upper layer against an unchanged lower. XFS over dm-thin uses a fresh loop-backed thin pool and includes device-mapper commands. These candidates omit the daemon’s history and merge bookkeeping.
- Plain directory controls run the same edits, Git commands, builds and tests on private file copies. Build overhead is the percent change in mean build time from that filesystem’s control for the same layout and agent count. The C workload exercises build isolation. Use a representative project before predicting a full toolchain’s performance.
- Read each distribution as mean, p50, p95, p99 and count. Percentiles use nearest rank. A high percentile can equal the largest sample. At two branch samples, inspect both values. First bursts can already use warm caches.
- CPU and wall time cover each workload through verification. The runner samples one new cgroup per trial every 50 ms. Peaks can miss short allocations and shared file pages may be charged elsewhere. Disk use is the change in allocated guest space after a flush. Guest allocations and host write traffic are different quantities.
