# Btrfs and XFS for parallel workspaces

Compare the two implementations of the daemon (D1) and the cost of placing copy-on-write at different layers. The workspace stores project and Git files. A build directory follows a live branch and stays out of a restored checkpoint (D9).

## Recommendation

Use **Btrfs and one view per agent** for frequent branching and checkpoints on this workload. Eight and sixteen independent agents stayed below 100 ms at the 95th percentile for a checkpoint reply. With sixteen writers issuing separate checkpoints for one shared view, even Btrfs exceeded that target.

Use **reflink-enabled XFS** for an existing XFS deployment when captures are infrequent and the measured pause fits the application. In sixteen independent views, XFS finished Git commits and small builds faster. Its checkpoint walk and change scan cost more than those savings over a full round. Keep build output out of checkpoints on both stores.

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

The full profile at `6783be1` rotated the backend order. All 144 trials completed with 42,548 observations. Each row pools two repeats of eight steps. Times are milliseconds. **Reply** and **Next** have 128 observations at eight agents and 256 at sixteen. **Round** measures all requests together through the last drain. It has 16 observations, so its p95 is the slowest round. The [performance targets](architecture.md#performance) apply here to p95 reply time and mean build overhead.

| Agents | Views | Store | Reply p50 / p95 / p99 | Next p50 / p95 | Round p50 / p95 | Build overhead |
| --- | --- | --- | --- | --- | --- | --- |
| 8 | independent | Btrfs | 34.6 / 63.3 / 72.2 | 15.4 / 25.8 | 58.9 / 95.7 | +20.6% |
| 8 | independent | XFS | 807.1 / 1,297.5 / 1,340.4 | 627.1 / 1,112.5 | 1,520.1 / 2,048.5 | +15.7% |
| 8 | shared | Btrfs | 36.0 / 63.6 / 73.4 | 46.1 / 66.2 | 83.0 / 123.8 | -1.9% |
| 8 | shared | XFS | 1,994.3 / 3,734.8 / 4,258.0 | 1,006.6 / 1,940.8 | 5,070.4 / 6,449.7 | +20.3% |
| 16 | independent | Btrfs | 55.8 / 84.4 / 89.9 | 20.2 / 45.9 | 89.7 / 128.3 | +21.4% |
| 16 | independent | XFS | 2,377.6 / 3,441.7 / 3,923.0 | 734.4 / 1,563.0 | 3,455.7 / 4,460.2 | +3.6% |
| 16 | shared | Btrfs | 60.4 / 126.9 / 163.3 | 77.4 / 130.1 | 158.0 / 209.1 | -0.8% |
| 16 | shared | XFS | 5,084.8 / 10,763.9 / 12,601.7 | 2,637.3 / 6,710.2 | 13,296.5 / 19,582.4 | -6.8% |

The small C build missed the 10% overhead target in four of these eight cases. For example, in sixteen independent views the mean changed from 267.5 to 324.9 ms on Btrfs and from 271.0 to 280.6 ms on XFS. These builds include starting a mount namespace and compiler. The control runs file edits and Git commands without taking checkpoints.

## One checkpoint for a shared view

The shared profile at `4603acf` ran 16 trials with 9,712 observations. Each agent committed its changes to the shared index before the application requested any checkpoints. The application either sent one request per agent or sent a single request for the group. Both restored the first round with every commit present.

These are times in milliseconds from the first request through the last change-log drain. Each cell covers 16 rounds, so p95 is the slowest round.

| Agents | Store | Per agent p50 / p95 | One per round p50 / p95 | Ratio of medians |
| --- | --- | --- | --- | --- |
| 8 | Btrfs | 87.2 / 125.9 | 86.6 / 122.5 | 1.0x |
| 8 | XFS | 5,209.6 / 6,425.0 | 1,054.2 / 1,270.5 | 4.9x |
| 16 | Btrfs | 153.5 / 202.3 | 125.4 / 160.4 | 1.2x |
| 16 | XFS | 12,788.6 / 18,297.7 | 1,337.3 / 1,777.8 | 9.6x |

The daemon gives each request its own ID. At 16 agents, asking once avoided 15 XFS tree walks. Use separate requests when writers need distinct restore points. In either case, [drain every writer](viewfs-guests.md#shared-access), including any background Git jobs.

## Git and resource use

Commit latency includes waiting for the Git index. The other columns average the two trials. Peak is the highest sampled cgroup memory charge, including file cache. File is the peak file-backed portion sampled independently. Disk includes setup, the views, their saved versions and one restore.

| Agents | Views | Store | Commit p50 / p95, ms | Wall, s | CPU, s | Peak MiB | File MiB | Disk MiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 8 | independent | Btrfs | 43.0 / 71.1 | 4.0 | 10.8 | 158.8 | 89.6 | 125.2 |
| 8 | independent | XFS | 32.2 / 70.8 | 24.2 | 59.0 | 1,462.4 | 1,134.1 | 222.2 |
| 8 | shared | Btrfs | 114.3 / 215.5 | 5.2 | 10.8 | 110.5 | 56.1 | 72.2 |
| 8 | shared | XFS | 110.3 / 203.4 | 46.2 | 58.9 | 1,659.4 | 1,313.0 | 223.6 |
| 16 | independent | Btrfs | 103.7 / 152.5 | 6.8 | 22.6 | 294.6 | 155.1 | 226.3 |
| 16 | independent | XFS | 60.4 / 114.5 | 51.6 | 136.0 | 3,229.4 | 2,510.4 | 461.7 |
| 16 | shared | Btrfs | 256.7 / 448.1 | 9.3 | 21.9 | 171.6 | 74.1 | 103.9 |
| 16 | shared | XFS | 236.2 / 439.7 | 119.6 | 157.1 | 4,481.3 | 3,570.4 | 504.7 |

## Copy-on-write placement

Checkpoint p50 / p95 in milliseconds for the storage candidates. Each agent asks for a checkpoint. The XFS overlay pays to preserve each changed upper tree. The dm-thin candidate snapshots a separate filesystem per view. Both incur extra work to manage the underlying layers (D1).

| Candidate | 8 separate | 8 shared | 16 separate | 16 shared |
| --- | --- | --- | --- | --- |
| Btrfs snapshot | 34.9 / 53.6 | 30.0 / 43.4 | 56.8 / 123.1 | 43.7 / 95.2 |
| XFS reflink | 835.0 / 1,328.7 | 1,049.3 / 1,818.2 | 1,920.4 / 2,814.1 | 2,809.0 / 4,113.2 |
| XFS overlay | 60.7 / 128.3 | 345.6 / 630.6 | 115.9 / 295.9 | 1,260.4 / 2,525.7 |
| XFS dm-thin | 206.6 / 372.2 | 331.6 / 603.5 | 283.4 / 430.7 | 641.4 / 1,150.9 |

## Large trees

Each cell gives repeat one / repeat two in milliseconds for 100,000 files. The Btrfs daemon met the one-second branch target in both trials. An XFS branch creates a writable tree and then its retained base. Writers can resume after the first clone (D9). Branch time includes both walks.

| Backend | Branch, ms | Checkpoint, ms | Restore, ms |
| --- | --- | --- | --- |
| Btrfs daemon | 17.0 / 11.6 | 5.2 / 3.2 | 12.9 / 7.2 |
| XFS daemon | 24,206.9 / 24,801.9 | 12,349.9 / 12,535.1 | 12,066.6 / 12,459.9 |
| Btrfs snapshot | 7.3 / 9.2 | 3.3 / 2.7 | 9.5 / 7.9 |
| XFS reflink | 9,926.2 / 9,819.1 | 9,931.2 / 9,848.9 | 9,950.0 / 10,322.2 |
| XFS overlay | 21.1 / 24.2 | 3.0 / 3.4 | 17.7 / 12.2 |
| XFS dm-thin | 120.4 / 132.6 | 63.6 / 85.1 | 68.0 / 71.7 |

The overlay starts with a fixed lower tree and just one modified file in the upper layer. Its advantage shrinks as more entries change. The dm-thin times include pool commands and exclude provisioning the initial volume. These results support testing layered storage for large, rarely changed inputs. Only the two daemon rows implement the full workspace contract.

## Retained history

Each timed window starts at the given depth and adds 32 checkpoints. The p50 / p95 reply times in milliseconds pool 64 requests per filesystem across the two repeats. Both daemons restored the earliest version after 5,032 checkpoints.

| Already retained | Btrfs p50 / p95 | XFS p50 / p95 |
| --- | --- | --- |
| 0 | 15.2 / 41.3 | 128.1 / 215.8 |
| 1,200 | 19.2 / 42.7 | 138.8 / 239.1 |
| 4,800 | 28.1 / 55.4 | 150.8 / 267.0 |
| 5,000 | 17.0 / 34.2 | 124.2 / 227.5 |

Neither series increased steadily. This case uses 160 files and no Git history. Use the project workload to size a real view and repeat the depth test with representative file counts before choosing a retention policy.
