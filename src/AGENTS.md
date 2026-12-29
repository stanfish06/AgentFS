# src

The daemon, its command line client and the system calls below them. Read `docs/architecture.md` (Contracts, Storage, Flows, Failure handling) and records D1, D7, D9, D10, D16 and D17 in `docs/design.md`.

## Layout

- `src/main.zig`: the `agentfs` program, daemon and client.
- `src/server.zig`: the socket and the requests.
- `src/store.zig`: workspaces, views, checkpoints and the clean-up after a crash.
- `src/changes.zig`: what changed between two checkpoints of a view.
- `src/log.zig`: the files of the change log.
- `src/merge.zig`: what two states become together, decided without writing anything.
- `src/repository.zig`: what each file in a git repository is for, whether git is at work there, and the copies that git merges.
- `src/git.zig`: merges two versions of a repository with git, as a program without rights.
- `src/write.zig`: puts the result of a merge into a view.
- `src/rebase.zig`: takes the parent's changes into a view, and those of the view into its parent.
- `src/steps.zig`: which program merges a file that both sides changed, and what to make of its result.
- `src/runner.zig`: runs these programs without rights, as a process of its own.
- `src/keys.zig`: the merge of data files by their keys, as such a program.
- `src/lists.zig`: finds the same items in three versions of a list.
- `src/order.zig`: finds one order for the entries of three versions.
- `src/csv.zig`: the merge of tables by rows and columns.
- `src/tables.zig`: finds tables of TOML that both sides changed in ways that do not fit.
- `src/tree.zig`, `src/json.zig`, `src/toml.zig`, `src/yaml.zig`: read a data file as a tree that knows where each value is in the text.
- `src/edit.zig`: saves a view before and after its files are replaced, and brings the old ones back after a failure or a crash.
- `src/conflicts.zig`: the files that a rebase could not decide.
- `src/diff.zig`: finds the checkpoint that two branches both go back to, and what each changed since.
- `src/freezer.zig`: pauses sandboxes and remembers which.
- `src/btrfs.zig` handles subvolumes and snapshots. `src/xfs.zig` handles reflink trees, file identity and retirement.
- `src/mount.zig`: overlay and bind mounts, used by the benchmark.
- `src/sys.zig`: errors, folders, attributes and clocks.
- `src/kernel_headers.h`: headers the tests compare our structs with.

## Rules

- Call the kernel directly; do not start `btrfs` or `mount` as a process (D7).
- Before using a system call wrapper from `std.os.linux`, compare its arguments with the kernel's (D7).
- Structs passed to the kernel are `extern struct` with a test against `src/kernel_headers.h`.
- An operation of several steps undoes the finished ones with `errdefer` (D7).
- Open a path inside a view with `sys.openBeneath`. Programs in the sandbox control what is there.
- Between freeze and thaw do only what has to happen while the sandboxes stand still (D10).
- Before the first change to the files of a view, note the way back with `History.setWayBack`. A request that reads or saves a view calls `Store.mend` first.
- Wait for a folder to reach the disk with `Store.sync`, one request at a time. Older kernels have a fault when several do it at once.
- Start other programs only through `src/runner.zig`, which takes their rights away (D13). Read what they leave as if an agent had written it, also what `src/git.zig` leaves.
- New state goes into an attribute or a folder, never into a second record (D16).
- Recheck both stores with `make checks-vm` and `make checks-xfs-vm`.
