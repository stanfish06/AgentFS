# Testing

The testing standard for every module. Commands are `Makefile` targets run from the repo root inside `nix develop`.

## Workflow

```mermaid
flowchart LR
    check["make check"] --> flow{"touches src or a candidate?"}
    flow -->|"yes"| vm["make checks-vm and make checks-xfs-vm"]
    flow -->|"no"| commit["git commit"]
    vm --> commit
    commit -->|"pre-commit hook"| staged["check staged files"]
    staged --> done["share the change"]
```

## Layers

| Layer | Tool | Covers | Command |
| --- | --- | --- | --- |
| Docs | agentdoc | Links, cited sections, decision IDs, route budget | `make docs` |
| State models | agentdoc and TLC | Each invariant and temporal property, then every reachable state against the handler predicates in the architecture | `make models` |
| Lint | zig fmt, ruff, ty, shellcheck, shfmt, nixfmt | Format, lint and types | `make lint` |
| Unit | Zig, Go and Python | Kernel ABI, paths, deltas, merges, file requests and the FUSE wire protocol | `make test` |
| Btrfs | pytest | Storage candidates and daemon behavior including cgroup writers | `make checks-vm` |
| XFS | pytest | Same daemon operations, reflink sharing, change detection and recovery | `make checks-xfs-vm` |
| File service | Go race detector and systemd | Private socket, mutual TLS, conditional edits and a forced restart | `make checks-api` and `make checks-api-vm` |
| Mounts | Linux FUSE | Three local mounts, protocol limits, Git, builds and locks | `make checks-viewfs` |
| Guests | Kata on QEMU or Cloud Hypervisor and standalone Firecracker | Two real guests sharing a view with the host and file API | `make checks-guests`, with `GUEST_FS=btrfs` or `xfs` and `KATA_VMM=qemu` or `clh` |
| Storage comparison | VM on two disks | Daemons, raw copies, OverlayFS, plain builds and optional dm-thin | `make compare-vm ARGS=--dm-thin` |
| Warm builds | Cargo, TypeScript and Vite | Independent views against private copies on both filesystems | `make compare-builds` |
| Benchmark | fio, real builds, `bench/small_files.zig` | Speed, memory and disk use of the candidates | `make bench` |

## End-to-end flows

| Flow | Passes when |
| --- | --- |
| Branch | A child has the parent's files and build output, and neither sees the other's later changes |
| Checkpoint and restore | After random changes, every restored state equals the folder as it was |
| Checkpoint under writers | Every write that returned before the pause is in the checkpoint, in order |
| Shared view | Eight processes lock, append and rename in one view without losing a line |
| Daemon killed | After 40 kills under load, every answered request is in effect, nothing unfinished is left and no sandbox stays frozen |
| Power loss | A copy of the disk taken right after an answer holds what the answer reported, also when 8 agents ask at once |
| Hostile view | Links, nested subvolumes and bad names never reach a file outside the view |
| Change list | The Btrfs stream or XFS scan accounts for changed, deleted and renamed paths |
| File clients | Competing revisions cannot both replace the same version. Service restart preserves acknowledged file bytes |
| Guest loss | All clients agree on exclusive create and locks. Killing Firecracker releases advisory locks. A replacement guest sees the commits. Checkpoint and restore after shutdown recover Git and exclude build output |
| Change log | After random work, the list of a checkpoint turns the files before into the files after and names nothing else |
| Compare branches | After random work in branches of branches, both lists of a `diff` turn the common start into each branch, also when views and checkpoints were deleted since |
| Rebase | After random work in a parent and its branches, a branch holds the files that a model works out from the files alone, with git for text that both changed, and each conflict has its three versions |
| Merge programs | Text that both sides changed in different lines has both changes after a rebase, and so have JSON, TOML, YAML and CSV with changes under different keys or in different cells. A program that fails, hangs or leaves no file makes a conflict with the reason. None can reach other files, processes or the network |
| Data files | After random changes on both sides of a document, the merged file has the values and comments that a model works out. Its text is the one that a single author would have written |
| Git repositories | When both sides have new commits, the branch has all of them after a rebase and passes `git fsck`. `git status` names only what was not committed. After random work with git on both sides, commits, branches, tags, notes, stashes, settings and files are what `docs/repositories.md` says |
| Merge | After random work, a branch and its parent hold the files that the model works out from both. A merge is refused only when a file would come out that neither has |
| Agents at once | Six agents that merge into one parent and all edit one file lose no file and no line |
| Rebase or merge cut off | When the daemon is killed, the power fails or the disk is full, each view has all its old files or all the new ones, and no sandbox runs on a mix. A git repository with new commits on both sides has all of its old state or the merged one, and passes `git fsck` |

## State models

`make models` uses `agentdoc check --json` and rejects unchecked, missing or unmatched TLA+/configuration pairs. `make docs` also checks links and module reading budgets. See the [state models](architecture.md#state-models) for bounds and handlers. Each model explores its own finite state space. They cover workspace history, capture and recovery, sharing and locks, merge conflicts, file API retries and the proposed replication protocol. The tests above exercise the actual kernel and runtimes.

Rounds checks the workflow for 8 and 16 agents. It counts completed edits, status checks, builds, tests, commits, checkpoint replies and drains. To check the failure path in a disposable copy, change the `Checking` guard from `drained = Goal` to `replied = Goal` in `docs/models/Rounds.tla`. The `Ordered` invariant must fail.

The routine Capture check keeps two queued requests alongside every combination of pending and stopped writers. For a deeper check set `Depth = 16` in `docs/models/Capture.cfg` in a disposable checkout and run `make models`. This passed with 367,200 distinct Capture states here. Each TLC pass took about 56 seconds, close to agentdoc 0.4.0’s 60-second per-pass limit. A timeout leaves the model unverified.

To model [background Git maintenance](viewfs-guests.md#shared-access) separately, keep `Depth = 2` and add `"git"` to `Writers` in a disposable copy of `Capture.cfg`. Run `make models`. This passed with 227,616 distinct Capture states. To reproduce an early capture, change only the `Barrier` guard in `Capture.tla` from `pending = {}` to `pending \subseteq {"git"}`. TLC must reject `Complete` with Git still pending during copy.

## Environment

`make storage-vm` checks two fresh 24 GiB disks, Btrfs with zstd:1 and XFS with reflinks. The guest checks the device serials and refuses disks with a signature. Each invocation has its own logs under `.vm/runs/`. Only the two scratch images from that run are removed on exit.

`make checks-vm` runs the Btrfs checks twice, as an ordinary user and as root. The VM needs KVM and no root on the host.

`make checks-xfs-vm` runs the daemon suite as root in a fresh VM. The dedicated Btrfs candidate tests are excluded there. `make storage-vm` also mounts, writes and reopens both development images in the guest.

Run `make guest-preflight` on x86-64 to check nested KVM, FUSE, vhost-vsock, containerd, Kata and Firecracker. See [guest mounts](viewfs-guests.md#verification).

`make checks` and `make bench` run on this machine and need the volume. `make volume` creates it as an image file in `.volume/` and asks for the sudo password to mount it. After a reboot, run it again.

## Benchmark

Use the [comparison guide](bench-comparison.md) for storage placement, large trees and history depth. Use the [guest matrix](viewfs-guests.md#verification) to isolate mount costs. Use `make bench-api` for local socket latency or `make bench-api-vm` for the same service on both filesystems.

`make compare-builds` fetches the fixtures and runs warm builds offline in a 12 GiB VM. It alternates private copies and daemon branches, verifies each artifact and writes paired timings under `bench/results/*-builds/`. For a short check run `make compare-builds ARGS="--agents 8 --steps 1 --repeats 1"`.

The older build benchmark runs on Btrfs.

`make fetch` downloads ripgrep and the packages of a small React app into `bench/.cache/`. `make bench` runs `bench/bench.toml`, and `make bench-quick` a small version. Each run writes `report.md`, every single value, its options and a log to a folder in `bench/results/`.

`make bench-vm` runs the small version in the VM, and `make bench-vm CONFIG=bench.toml` the full one, which takes about 25 minutes.

Compare candidates within one run only. An image file on another file system is slower than a partition, and a VM is slower again.

## Rules

- A bug fix comes with a test that fails before the fix.
- Assertions state what a requirement or a program relies on. A test that copies the current output proves nothing.
- A candidate that cannot do something is listed in `KNOWN_LIMITS` with the reason. These entries are strict: the checks fail when a kernel changes the behaviour.
- A flaky test gets fixed or removed in the change that finds it; retries stay at 0.
- A benchmark number in the docs names the run conditions.
