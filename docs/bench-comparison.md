# Btrfs and XFS for parallel workspaces

Compare the two implementations of the daemon (D1) and the cost of placing copy-on-write at different layers. The workspace stores project and Git files. A build directory follows a live branch and stays out of a restored checkpoint (D9).

## Recommendation

Use **Btrfs and one view per agent** for frequent branches and checkpoints. With 16 agents the p95 reply took 66 ms. The whole round including change-log processing took 87 ms at p95 in separate views and 105 ms in one shared view.

Use **reflink-enabled XFS** for an existing XFS deployment when captures are infrequent and the measured pause fits the application. In 16 independent views its median Git commit was faster (28 vs 46 ms), but its p95 checkpoint reply took 1.28 s. XFS also had shorter [conditional edits over the socket](fileapi-usage.md#local-request-latency) at 16 clients (24 vs 67 ms at p95). [Warm builds](#warm-builds) on both stores stayed within 4% of private copies. Keep build output out of checkpoints on both stores.

When several agents share one view and want the same restore point, [coordinate one checkpoint](#one-checkpoint-for-a-shared-view) after the last commit. Give each agent the returned ID.

## Running

In `nix develop` after `make setup`, use KVM on an otherwise idle Linux host. No downloads of test projects or host filesystem mounts are needed.

```bash
make storage-vm
make compare-vm ARGS=--dm-thin
make compare-vm CONFIG=compare.toml ARGS=--dm-thin
make compare-vm CONFIG=compare-shared.toml
```

The first comparison exercises every concurrency level with a small tree. The second runs two repeats, 144 trials in all. Omit `ARGS` to skip block snapshots. `ARGS=--plan` prints the selected trials. `ARGS=--dm-thin-only` and `ARGS=--controls-only` run subsets. Set `CONFIG` to a TOML file relative to `bench/`. See `bench/compare.toml` for sizes, repetitions and the free-space guard.

The shared profile runs only the two daemons at 8 and 16 agents. Each writer still commits its own edits. The `shared` layout then sends one checkpoint per agent. In `shared-once`, a coordinator sends one request after every writer stops. Compare the time for the entire checkpoint round and account for the different numbers of saved versions.

Each run gets a new directory under `bench/results/`. A trial enters `results.jsonl` only after verification and cleanup. Check for a completed `report.md` and a successful process exit. `system.json` records the guest, mount options and backend order.

Match UTC trial times in `run.log` to `host-load.csv` in the `.vm/runs/` directory printed at launch. Each 30-second heartbeat records the CPU count and the host’s one-, five- and fifteen-minute load averages. These include the VM itself. Check plain-directory times across repeats before attributing a change to the filesystem.

## Workloads

| Workload | Full profile |
| --- | --- |
| Project | 1, 4, 8 or 16 agents, each in a separate view or sharing one. Each agent rewrites 20 files per step alongside 1,024 static files. Eight rounds run Git status, compile a C executable, check its output, commit and checkpoint. A shared index serializes commits. |
| Branch | Branch and restore a tree of 100,000 files of 4 KiB each. Check file count and isolation after a later write. |
| History | Eight agents share a small tree. At 0, 1,200, 4,800 and 5,000 retained checkpoints they run four bursts of eight requests. The first checkpoint must still restore. Only daemon backends have this workload. |

A project restore must return the early file versions, the expected Git commit count, a clean index and no build outputs. Git must pass `fsck`. The runner disables automatic Git maintenance for its own commands so a detached repack cannot race a checkpoint. These tests measure synchronized edit, build and checkpoint phases. They exclude VM boot and concurrent writes during capture.

## Interpreting the report

- Compare the two **daemon** rows for application latency. Checkpoint latency ends at the reply. The next request on that connection includes change-log processing. Burst throughput and checkpoint round duration include both.
- Raw Btrfs snapshots and XFS reflinks isolate storage costs. OverlayFS over XFS clones the upper layer against an unchanged lower. XFS over dm-thin uses a fresh loop-backed thin pool and includes device-mapper commands. These candidates omit the daemon’s history and merge bookkeeping.
- Plain directory controls run the same edits, Git commands, builds and tests on private file copies. Build overhead is the percent change in mean build time from that filesystem’s control for the same layout and agent count. The C workload exercises build isolation. Use a representative project before predicting a full toolchain’s performance.
- Read each distribution as mean, p50, p95, p99 and count. Percentiles use nearest rank. A high percentile can equal the largest sample. At two branch samples, inspect both values. First bursts can already use warm caches.
- CPU and wall time cover each workload through verification. The runner samples one new cgroup per trial every 50 ms. Peaks can miss short allocations and shared file pages may be charged elsewhere. Disk use is the change in allocated guest space after a flush. Guest allocations and host write traffic are different quantities.

## Project measurements

One KVM guest used Linux 6.18.68, eight virtual CPUs and 8 GiB of memory. The two 24 GiB disposable disks shared one host NVMe drive on a Ryzen 7 8845HS. The host used ext4. The guest used Btrfs with zstd:1 and XFS with reflinks and no compression. This compares the configured stacks, including their caches, on one machine.

The full profile at `46b96ac` rotated the backend order. All 144 trials completed with 42,548 observations. The host’s one-minute load average ranged from 0.98 to 6.49 over 64 samples on 16 logical CPUs.

Each row pools two repeats of eight steps. Times are milliseconds. **Reply** and **Next** have 128 observations at eight agents and 256 at sixteen. **Round** measures all requests together through the last drain. It has 16 observations, so its p95 is the slowest round. The [performance targets](architecture.md#performance) apply here to p95 reply time and mean build overhead.

| Agents | Views | Store | Reply p50 / p95 / p99 | Next p50 / p95 | Round p50 / p95 | Build overhead |
| --- | --- | --- | --- | --- | --- | --- |
| 8 | independent | Btrfs | 22.7 / 29.2 / 30.3 | 9.2 / 18.7 | 34.6 / 43.7 | +1.7% |
| 8 | independent | XFS | 401.3 / 489.5 / 497.4 | 261.5 / 296.6 | 675.5 / 795.3 | -4.0% |
| 8 | shared | Btrfs | 28.0 / 43.2 / 50.6 | 32.4 / 41.0 | 62.7 / 84.4 | -0.4% |
| 8 | shared | XFS | 1,216.4 / 2,365.6 / 2,619.5 | 325.9 / 464.2 | 2,591.2 / 3,201.3 | -1.7% |
| 16 | independent | Btrfs | 50.1 / 65.9 / 69.8 | 13.6 / 24.8 | 72.3 / 86.6 | -1.6% |
| 16 | independent | XFS | 1,137.1 / 1,282.0 / 1,342.0 | 346.4 / 408.4 | 1,562.2 / 1,718.1 | +0.8% |
| 16 | shared | Btrfs | 48.0 / 71.7 / 77.2 | 49.4 / 66.7 | 99.9 / 104.9 | +0.4% |
| 16 | shared | XFS | 3,043.5 / 6,384.0 / 7,351.0 | 505.9 / 978.4 | 6,343.9 / 9,021.4 | -0.2% |

All eight mean build comparisons stayed within the 10% overhead target. In 16 independent views the C build averaged 133.0 ms on plain Btrfs and 130.9 ms in a branch. On XFS it averaged 130.4 and 131.5 ms. This includes starting a mount namespace and compiler. With only two repeats, small differences can change sign.

Check the controls before comparing runs. In a separate run at `db29d20` the 16-agent plain Btrfs mean went from 328 to 132 ms between repeats. The XFS control went from 340 to 131 ms. We excluded that run from these tables. In the reported run both 16-agent controls stayed between 130 and 137 ms for independent views.

## Warm builds

`make compare-builds` uses a 12 GiB guest with eight CPUs on the same host. It fetches dependencies once and builds offline in independent views. The run at `aa6cd5b` used ripgrep 16.0.0 with Rust 1.99.1 and a React fixture with Node 24.22.3, TypeScript 7.1.2 and Vite 8.4.5.

Each agent edits its own source. One warmup precedes two timed edits per repeat. The two repeats reverse the order of private copies and AgentFS branches. Each measured Cargo build must rebuild only the edited `rg` target and run it. Each web build must pass type checking and include the agent’s marker in a script referenced by the generated HTML.

All 768 measured builds passed. Times are means in seconds per build and per parallel batch. Batch time ends when the slowest agent finishes. The timer excludes creating the branch, checkpointing and checking the outputs.

| Project | Store | Agents | Builds per backend | Plain | Daemon | Delta | Plain batch | Daemon batch |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| rust | btrfs | 8 | 32 | 3.516 | 3.555 | +1.1% | 3.591 | 3.614 |
| rust | btrfs | 16 | 64 | 7.433 | 7.401 | -0.4% | 7.598 | 7.628 |
| rust | xfs | 8 | 32 | 3.440 | 3.420 | -0.6% | 3.530 | 3.499 |
| rust | xfs | 16 | 64 | 7.053 | 7.045 | -0.1% | 7.207 | 7.251 |
| web | btrfs | 8 | 32 | 1.249 | 1.267 | +1.4% | 1.290 | 1.300 |
| web | btrfs | 16 | 64 | 2.452 | 2.445 | -0.3% | 2.574 | 2.553 |
| web | xfs | 8 | 32 | 1.219 | 1.265 | +3.8% | 1.258 | 1.306 |
| web | xfs | 16 | 64 | 2.500 | 2.505 | +0.2% | 2.596 | 2.618 |

## One checkpoint for a shared view

The shared profile at `46b96ac` ran 16 trials with 9,712 observations. The host’s one-minute load average ranged from 1.80 to 2.94. Each agent committed its changes to the shared index before the application requested any checkpoints. The application either sent one request per agent or sent a single request for the group. Both restored the first round with every commit present.

These are times in milliseconds from the first request through the last change-log drain. Each cell covers 16 rounds, so p95 is the slowest round.

| Agents | Store | Per agent p50 / p95 | One per round p50 / p95 | Ratio of medians |
| --- | --- | --- | --- | --- |
| 8 | Btrfs | 64.9 / 81.5 | 57.3 / 62.2 | 1.1x |
| 8 | XFS | 2,734.8 / 3,307.4 | 574.1 / 680.1 | 4.8x |
| 16 | Btrfs | 101.7 / 107.6 | 90.0 / 98.0 | 1.1x |
| 16 | XFS | 6,796.2 / 9,226.7 | 744.7 / 987.3 | 9.1x |

The daemon gives each request its own ID. At 16 agents, asking once avoided 15 XFS tree walks and cut median round time from 6.80 s to 745 ms. Use separate requests when writers need distinct restore points. In either case, [drain every writer](viewfs-guests.md#shared-access), including any background Git jobs.

## Git and resource use

Commit latency includes waiting for the Git index. The other columns average the two trials. Peak is the highest sampled cgroup memory charge, including file cache. File is the peak file-backed portion sampled independently. Disk includes setup, the views, their saved versions and one restore.

| Agents | Views | Store | Commit p50 / p95, ms | Wall, s | CPU, s | Peak MiB | File MiB | Disk MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 8 | independent | Btrfs | 17.5 / 33.7 | 1.7 | 6.7 | 151.5 | 89.6 | 122.6 |
| 8 | independent | XFS | 17.2 / 35.4 | 11.8 | 37.7 | 1,461.7 | 1,134.1 | 222.2 |
| 8 | shared | Btrfs | 65.8 / 106.9 | 2.6 | 6.4 | 112.4 | 56.5 | 72.2 |
| 8 | shared | XFS | 62.0 / 100.4 | 23.5 | 34.9 | 1,659.2 | 1,312.9 | 223.6 |
| 16 | independent | Btrfs | 45.7 / 76.3 | 3.1 | 13.7 | 288.0 | 155.1 | 220.6 |
| 16 | independent | XFS | 27.8 / 63.2 | 25.9 | 87.3 | 3,228.5 | 2,510.3 | 461.7 |
| 16 | shared | Btrfs | 155.3 / 262.5 | 4.9 | 13.8 | 155.7 | 74.7 | 103.7 |
| 16 | shared | XFS | 145.9 / 249.8 | 58.1 | 90.4 | 4,480.7 | 3,570.9 | 504.7 |

## Copy-on-write placement

Checkpoint p50 / p95 in milliseconds for the storage candidates. Each agent asks for a checkpoint. The XFS overlay pays to preserve each changed upper tree. The dm-thin candidate snapshots a separate filesystem per view. Both incur extra work to manage the underlying layers (D1).

| Candidate | 8 separate | 8 shared | 16 separate | 16 shared |
| --- | --- | --- | --- | --- |
| Btrfs snapshot | 30.3 / 43.8 | 25.8 / 35.2 | 50.9 / 86.4 | 36.8 / 58.7 |
| XFS reflink | 347.3 / 397.7 | 487.1 / 597.3 | 834.5 / 952.7 | 1,300.1 / 1,685.5 |
| XFS overlay | 38.8 / 49.4 | 154.0 / 240.4 | 68.5 / 104.5 | 551.2 / 945.0 |
| XFS dm-thin | 129.9 / 169.3 | 224.5 / 439.7 | 195.8 / 230.3 | 444.0 / 811.9 |

## Large trees

Each cell gives repeat one / repeat two in milliseconds for 100,000 files. The Btrfs daemon met the one-second branch target in both trials. An XFS branch creates a writable tree and then its retained base. Writers can resume after the first clone (D9). Branch time includes both walks.

| Backend | Branch, ms | Checkpoint, ms | Restore, ms |
| --- | --- | --- | --- |
| Btrfs daemon | 10.3 / 6.8 | 2.4 / 2.1 | 6.4 / 6.0 |
| XFS daemon | 14,834.3 / 14,731.1 | 7,393.1 / 7,385.4 | 7,426.9 / 7,468.6 |
| Btrfs snapshot | 5.0 / 5.4 | 2.0 / 2.0 | 4.7 / 4.2 |
| XFS reflink | 6,016.8 / 6,052.7 | 5,987.3 / 5,925.5 | 6,024.8 / 6,109.0 |
| XFS overlay | 5.0 / 4.5 | 1.5 / 1.6 | 4.9 / 5.6 |
| XFS dm-thin | 83.3 / 90.9 | 54.8 / 49.0 | 40.8 / 39.5 |

The overlay starts with a fixed lower tree and just one modified file in the upper layer. Its advantage shrinks as more entries change. The dm-thin times include pool commands and exclude provisioning the initial volume. These results support testing layered storage for large, rarely changed inputs. Only the two daemon rows implement the full workspace contract.

## Retained history

Each timed window starts at the given depth and adds 32 checkpoints. The p50 / p95 reply times in milliseconds pool 64 requests per filesystem across the two repeats. Both daemons restored the earliest version after 5,032 checkpoints.

| Already retained | Btrfs p50 / p95 | XFS p50 / p95 |
| --- | --- | --- |
| 0 | 9.4 / 16.6 | 75.4 / 127.9 |
| 1,200 | 11.8 / 20.7 | 80.9 / 133.3 |
| 4,800 | 15.5 / 34.8 | 82.4 / 144.1 |
| 5,000 | 14.3 / 37.1 | 80.7 / 141.1 |

Btrfs p95 rose from 16.6 to 37.1 ms across these windows. XFS p95 ranged from 127.9 to 144.1 ms. This case uses 160 files and no Git history. Repeat the depth test with representative file counts before choosing a retention policy.
