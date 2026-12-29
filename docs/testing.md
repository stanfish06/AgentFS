# Testing

The testing standard for every module. Commands are `Makefile` targets run from the repo root inside `nix develop`.

## Workflow

```mermaid
flowchart LR
    commit["git commit"] -->|"pre-commit hook"| staged["format and lint staged files"]
    staged --> check["make check: docs, format, lint, types, unit tests"]
    check --> flow{"touches src or a candidate?"}
    flow -->|"yes"| vm["make checks-vm"]
    flow -->|"no"| done["share the change"]
    vm --> done
```

## Layers

| Layer | Tool | Covers | Command |
| --- | --- | --- | --- |
| Docs | agentdoc | Links, cited sections, decision IDs, route budget | `make docs` |
| State models | agentdoc and TLC | Each invariant and temporal property, then every reachable state against the handler predicates in the architecture | `make models` |
| Lint | zig fmt, ruff, ty, shellcheck, shfmt, nixfmt | Format, lint and types | `make lint` |
| Unit | zig test | Struct layouts and request numbers against the kernel headers, path handling, adding up and merging lists of changes | `make test` |
| Checks | pytest on real btrfs | The behaviour D8 to D10 rest on, and the daemon with real sandboxes | `make checks-vm` or `make checks` |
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
| Change list | `btrfs send` names exactly the changed, deleted and renamed paths |
| Change log | After random work, the list of a checkpoint turns the files before into the files after and names nothing else |
| Compare branches | After random work in branches of branches, both lists of a `diff` turn the common start into each branch, also when views and checkpoints were deleted since |
| Rebase | After random work in a parent and its branches, a branch holds the files that a model works out from the files alone, with git for text that both changed, and each conflict has its three versions |
| Merge programs | Text that both sides changed in different lines has both changes after a rebase, and so have JSON, TOML, YAML and CSV with changes under different keys or in different cells. A program that fails, hangs or leaves no file makes a conflict with the reason. None can reach other files, processes or the network |
| Data files | After random changes on both sides of a document, the merged file has the values and comments that a model works out. Its text is the one that a single author would have written |
| Git repositories | When both sides have new commits, the branch has all of them after a rebase and passes `git fsck`. `git status` names only what was not committed. After random work with git on both sides, commits, branches, tags, notes, stashes, settings and files are what `docs/repositories.md` says |
| Merge | After random work, a branch and its parent hold the files that the model works out from both. A merge is refused only when a file would come out that neither has |
| Agents at once | Six agents that merge into one parent and all edit one file lose no file and no line |
| Rebase or merge cut off | When the daemon is killed, the power fails or the disk is full, each view has all its old files or all the new ones, and no sandbox runs on a mix. A git repository with new commits on both sides has all of its old state or the merged one, and passes `git fsck` |

## Environment

`make storage-vm` checks two fresh 24 GiB disks, Btrfs with zstd:1 and XFS with reflinks. The guest checks the device serials and refuses disks with a signature. Each invocation has its own logs under `.vm/runs/`. Only the two scratch images from that run are removed on exit.

`make checks-vm` runs the Btrfs checks twice, as an ordinary user and as root. The VM needs KVM and no root on the host.

The tests of the daemon need real root and run only in the VM.

`make checks` and `make bench` run on this machine and need the volume. `make volume` creates it as an image file in `.volume/` and asks for the sudo password to mount it. After a reboot, run it again.

## Benchmark

`make fetch` downloads ripgrep and the packages of a small React app into `bench/.cache/`. `make bench` runs `bench/bench.toml`, and `make bench-quick` a small version. Each run writes `report.md`, every single value, its options and a log to a folder in `bench/results/`.

`make bench-vm` runs the small version in the VM, and `make bench-vm CONFIG=bench.toml` the full one, which takes about 25 minutes.

Compare candidates within one run only. An image file on another file system is slower than a partition, and a VM is slower again.

## Rules

- A bug fix comes with a test that fails before the fix.
- Assertions state what a requirement or a program relies on. A test that copies the current output proves nothing.
- A candidate that cannot do something is listed in `KNOWN_LIMITS` with the reason. These entries are strict: the checks fail when a kernel changes the behaviour.
- A flaky test gets fixed or removed in the change that finds it; retries stay at 0.
- A benchmark number in the docs names the run conditions.
