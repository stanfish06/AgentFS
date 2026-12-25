# Design decisions

Each record states the context, the decision, the alternatives considered and the consequences. `docs/architecture.md` shows how the pieces fit together. To change a decision, edit its record and say what replaced what. `agentdoc index` rebuilds the table below from the records.

A record that begins with "Decided" was chosen by the project owner. One that begins with "Proposed" follows from tests or reading and waits for that choice.

| ID | Decision | Instead of |
| --- | --- | --- |
| D1 | The store is btrfs | XFS |
| D2 | The prototype covers files only | Process snapshots with CRIU or a microVM |
| D3 | Rights are per workspace | Rights per path |
| D4 | A failed merge goes to an agent or a person | Last writer wins |
| D5 | Only build output may be dropped | Dropping what `.gitignore` lists |
| D6 | Agents can share one view | One branch per agent, always |
| D7 | The daemon and the kernel layer are written in Zig | C |
| D8 | A view is a writable btrfs snapshot | overlayfs over subvolumes |
| D9 | Build folders are subvolumes of their own | Deleting build folders from the checkpoint |
| D10 | A checkpoint pauses the sandbox | Snapshot between two tool calls without a pause |
| D11 | A merge happens in a branch first | Switching the parent to the merged snapshot |
| D12 | Git merges a .git folder | Treating it as ordinary files |
| D13 | Merge steps are programs chosen by path | One text merge for everything |
| D14 | Folders of a live workspace can go idle | Whole branches only |

## D1. The store is btrfs

Decided.

Context: Branches and checkpoints need copies that cost nothing until something changes, and compression.

Decision: One btrfs volume holds every workspace, branch and checkpoint.

Alternatives:

- XFS: shares blocks between files but has no snapshots and no compression.

Consequences: A machine with another file system needs a btrfs partition or an image file. `scripts/volume.sh` makes an image file for development.

## D2. The prototype covers files only

Decided.

Context: DeltaBox (arXiv 2605.22781) and AgentFS for microVMs (arXiv 2612.33321) also capture process memory.

Decision: A branch or a restored state starts its processes fresh.

Alternatives:

- Process snapshots with CRIU or a microVM: they tie the design to one kind of sandbox.

Consequences: A dev server has to be started again after a restore.

## D3. Rights are per workspace

Decided.

Context: People and agents need different rights on the same store.

Decision: The rights are read, write, branch, commit and grant, on a workspace, for people, agents and roles. A holder of grant can pass on any part of its own rights.

Alternatives:

- Rights per path: they need a check on every access or a mount per path. They come after the prototype.

Consequences: Files that need other rights go into another workspace.

## D4. A failed merge goes to an agent or a person

Decided.

Context: No merge step can resolve every conflict.

Decision: The merge stops without touching the parent, and a hook sends the workspace, both branches, the paths and the three versions of each to the application. An agent or a person resolves it in the branch.

Alternatives:

- Last writer wins, as in Sandlock (arXiv 2605.26298): it drops work without a signal.
- First commit wins, as in BranchFS (arXiv 2602.08199): it refuses every later branch.

Consequences: The application decides who gets the event.

## D5. Only build output may be dropped

Decided. Replaces the first draft, which also dropped scratch files and took every path in `.gitignore` for build output.

Context: Space is saved by dropping files that can be made again. `.gitignore` also lists secrets, local databases and notes.

Decision: Build output is the build folders of the supported languages (`node_modules`, `dist`, `.next`, `.venv`, `__pycache__`, `target`, C and C++ build folders) plus what the policy file of a workspace names. Every other file, intermediate files included, stays recoverable.

Alternatives:

- `.gitignore` as the list: idle branches would lose files nobody can rebuild.

Consequences: An unknown large folder is kept until the policy file names it.

## D6. Agents can share one view

Decided.

Context: Subagents often work on the same files as the agent that started them.

Decision: Several sandboxes can open the same view and write to it at once. Work with a clear boundary gets a branch.

Alternatives:

- One branch per agent, always: agents that work closely together would merge after every step.

Consequences: A checkpoint of a shared view pauses every sandbox in it (D10). Agents in one view see each other's half-finished work. They also share btrfs's locks: 8 agents in one view read and wrote large files at 54% of the speed they had in 8 views, and created small files at 30% (Linux 6.18 VM, 8 CPUs, `bench/bench.toml`).

## D7. The daemon and the kernel layer are written in Zig

Decided. Replaces Rust in the first draft.

Context: The code consists of ioctls, mount calls and the clean-up after them. The daemon runs as root and reads requests from an application.

Decision: Zig, at the version pinned by `flake.lock`. `errdefer` undoes the earlier steps of an operation when a later one fails. Slices are bounds checked in the release mode we ship, ReleaseSafe. Kernel headers can be imported directly.

Alternatives:

- C: a stable language and the native one for kernel headers, but every error path is written by hand and nothing checks bounds.

Consequences: Zig is before 1.0, so an upgrade can need code changes. Its standard library can also be wrong: `mount_setattr` in 0.17.1 takes three arguments where the kernel takes five. Wrappers are tested against the kernel before use.

## D8. A view is a writable btrfs snapshot

Proposed. Replaces overlayfs mounts over btrfs subvolumes in the first draft.

Context: The draft used overlayfs so that agents share the page cache of files they all read, and because its writable layer lists what changed.

Decision: A view is a writable snapshot of the workspace, and a branch is a snapshot of a view. `btrfs send --no-data` between two snapshots lists the changes, renames included.

Alternatives:

- overlayfs over subvolumes: `bench/tests/test_candidates.py` shows two faults on Linux 6.18. A new file and an unrelated file from the layer below can report the same device and inode number, because subvolumes number their files independently. `cp` then refuses with "are the same file". `xino`, `index` and `redirect_dir` do not change this. Renaming a folder from the layer below fails with EXDEV unless `redirect_dir` is on, which needs real root.
- A kernel module, as in YoloFS (arXiv 2604.13536): it has to follow every kernel release.
- A FUSE file system: BranchFS reaches 19% of native read speed, or 82% with passthrough for file data only.

Consequences: Speed does not decide between the two. In the benchmark (Linux 6.18 VM, 8 CPUs, 8 agents) builds took 5.6 s on snapshots and 5.4 to 5.5 s on overlays for Rust, 1.5 s and 1.4 to 1.5 s for a web app, and checkpoints with a full build folder took 2 ms on both.

Memory is the price. Snapshots do not share the page cache, so 8 agents that read the same `node_modules` of 160 MB filled 1.7 GB, against 0.2 GB on overlays. One read-only subvolume of dependencies, mounted into every sandbox, would be cached once; whether package managers and build tools accept that is not tested yet.

`btrfs send` needs root, which the daemon has.

## D9. Build folders are subvolumes of their own

Proposed. Replaces deleting build folders from each checkpoint in the first draft.

Context: A checkpoint should not keep build output, because it would hold the disk space of every old build.

Decision: Each build folder in a view is a nested subvolume. btrfs leaves nested subvolumes out of a snapshot. A branch snapshots them separately, so it starts with the parent's build. A restored state starts with empty build folders.

Alternatives:

- Delete build folders from the checkpoint: the time grows with their size, and on overlayfs the old build folder of the layer below shows through, beside a newer lockfile.

Consequences: The daemon has to know a build folder when it is created. A folder that a tool creates itself is an ordinary folder until the daemon converts it. A rename between a build folder and the rest of the view is a copy.

## D10. A checkpoint pauses the sandbox

Proposed.

Context: btrfs writes out one file after another before it takes a snapshot. A process that keeps writing meanwhile can leave a snapshot that holds a later write without an earlier one, and in 3 of 1,600 checks a write that had returned was missing.

Decision: The daemon freezes the sandboxes of a view, takes the snapshot and thaws them. In 4,800 checks with paused writers nothing was missing or out of order.

Alternatives:

- Snapshot between two tool calls without a pause: background processes keep writing.
- `syncfs` before the snapshot: no returned write was missing, but the order between files still broke, and it writes out the data of every other agent.

Consequences: The pause lasts as long as the snapshot, which grows with the data not yet on disk. The application has to allow the freeze, for example through the cgroup of the container.

## D11. A merge happens in a branch first

Proposed. Replaces writing merged files straight into the parent.

Context: The parent's agent may be working. A merge that fails halfway would leave it with a mix.

Decision: The parent's state is merged into the child, where it can be built and tested. Then the daemon pauses the parent, takes a checkpoint, writes the changed paths and resumes it. If the parent changed since, the merge starts again.

Alternatives:

- Switch the parent to the merged snapshot: every sandbox needs a new mount, and running processes keep the old one.

Consequences: Programs in the parent see files replaced, as after `git pull`.

## D12. Git merges a .git folder

Decided.

Context: Merging the files of two `.git` folders one by one can corrupt the repository. Most workspaces have no `.git`, so git cannot be the general mechanism.

Decision: A `.git` folder is one unit with one merge step. The step fetches the child's commits into the parent's repository, and git merges the branches.

Alternatives:

- Treat it as ordinary files: indexes, packs and references would conflict or mix.

Consequences: Uncommitted changes are merged as files, like the rest of the workspace.

## D13. Merge steps are programs chosen by path

Proposed.

Context: Workspaces hold tables, sheets, documents and images as well as code.

Decision: AgentFS finds the paths changed on both sides and calls a merge step for each, chosen by a rule on the path. The step gets three versions and returns a merged file or a description of the conflict. AgentFS ships steps for text by lines, JSON, YAML and TOML by keys, and CSV by rows. The application adds its own for other formats.

Alternatives:

- One text merge for everything: it breaks sheets and other binary formats.

Consequences: A binary file without a step is a conflict when both sides changed it.

## D14. Folders of a live workspace can go idle

Proposed. The first draft put aside whole branches only.

Context: A workspace in use for weeks never goes idle as a whole, but most of its intermediate files are not used again.

Decision: The unit that goes idle is a folder or a branch without access for some time. Its files are packed with strong compression and come back when a process opens them or an agent asks.

Alternatives:

- Whole branches only: the workspace in use would only grow.

Consequences: The daemon has to know when a folder was last used. How files come back is open, see `docs/architecture.md` (Open questions).
