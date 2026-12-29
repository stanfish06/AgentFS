# bench

Compares ways to branch and checkpoint a workspace on Btrfs and XFS, checks the behaviour the design rests on, and tests the daemon. Read `docs/testing.md` (Benchmark, Environment, Rules) and records D8 to D10 in `docs/design.md`.

Read `docs/bench-comparison.md` (Running, Workloads, Interpreting the report).

## Layout

- `bench/compare.toml` and `bench/compare-quick.toml` configure the cross-filesystem trials. `bench/compare-shared.toml` compares saves per writer and per round. `bench/src/agentfs_bench/compare.py` schedules them, `bench/src/agentfs_bench/compare_workloads.py` verifies each workload, and `bench/src/agentfs_bench/comparison.py` writes the report.
- `bench/guests.py` launches both runtimes. `bench/guest.py` runs in each guest.
- `bench/src/agentfs_bench/compare_builds.py` checks warm Rust and web builds against private copies.
- `bench/tests/test_xfs.py` checks strict clones, metadata, races and recovery.
- `bench/bench.toml`, `bench/quick.toml`: the options of a run.
- `bench/driver.zig`, `bench/small_files.zig`: the program that makes the timed kernel calls and the small file load.
- `bench/src/agentfs_bench/candidates.py`: the mechanisms behind one interface.
- `bench/src/agentfs_bench/sources.py`: the workspaces a run starts from and what agents do in them.
- `bench/src/agentfs_bench/workloads.py`: the measurements.
- `bench/tests/test_candidates.py`: the checks and the known limits of each candidate.
- `bench/tests/test_daemon.py`: the behaviour of the daemon, with `bench/tests/daemon.py` to start it and its sandboxes.
- `bench/tests/test_changes.py`: the change log and comparisons of branches, with `bench/tests/work.py` to do random work and look at the files, and `bench/tests/lists.py` to check a list of changes against them.
- `bench/tests/test_rebase.py`, `bench/tests/test_merge.py`: rebases with their conflicts, and merges, with `bench/tests/model.py` to work out the result from the files alone.
- `bench/tests/test_git.py`: git repositories in views, with `bench/tests/repositories.py` to run git as an agent and to look at what it knows.
- `bench/tests/test_histories.py`: random work with git in a view and its parent, checked against the rules in `docs/repositories.md`.
- `bench/tests/test_steps.py`: the programs that merge files, their rules and what they can reach.
- `bench/tests/test_keys.py`: merges of data files by the rules in `docs/data-files.md`, with `bench/tests/documents.py` to make up documents and work out the result from their values.
- `bench/tests/test_crashes.py`: a daemon that is killed, a power loss and a full disk in the middle of a request.

## Rules

- Time a kernel operation inside `bench/driver.zig`, not around the start of a process.
- Every candidate runs the same workload code. A difference belongs in `candidates.py`.
- Build a project only through `Workspace.run`, which shows each view at the same path. Build output is not reusable at another path.
- A candidate change needs `make checks-vm`. Exercise XFS changes with `make checks-xfs-vm` and cross-filesystem workloads with `make compare-vm` (D8, D9, D10).
