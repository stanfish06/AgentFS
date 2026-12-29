# Design decisions

Each record states the context, the decision, the alternatives considered and the consequences. `docs/architecture.md` shows how the pieces fit together. To change a decision, edit its record and say what replaced what. `agentdoc index` rebuilds the table below from the records.

A record that begins with "Decided" was chosen by the project owner. One that begins with "Proposed" follows from tests or reading and waits for that choice.

| ID | Decision | Instead of |
| --- | --- | --- |
| D1 | One local store uses Btrfs or reflink-enabled XFS | Requiring Btrfs on every host |
| D2 | The prototype covers files only | Process snapshots with CRIU or a microVM |
| D3 | Rights are per workspace | Rights per path |
| D4 | A failed merge goes to an agent or a person | Last writer wins |
| D5 | Only build output may be dropped | Dropping what `.gitignore` lists |
| D6 | Agents can share one view | One branch per agent, always |
| D7 | The daemon and the kernel layer are written in Zig | C |
| D8 | A view is a native writable tree | overlayfs over subvolumes |
| D9 | Build paths travel with a branch and stay out of history | Deleting build folders from the checkpoint |
| D10 | A checkpoint pauses the sandbox | Snapshot between two tool calls without a pause |
| D11 | A merge happens in a branch first | Switching the parent to the merged snapshot |
| D12 | Git merges a .git folder | Treating it as ordinary files |
| D13 | Merge steps are programs chosen by path | One text merge for everything |
| D14 | Folders of a live workspace can go idle | Whole branches only |
| D15 | Agents link dependencies from one package store | Installed packages in each view |
| D16 | The folders of the store are the only record | A database beside the store |
| D17 | Every checkpoint lists its changes | Comparing folders when asked |
| D18 | A branch has one base that a rebase moves | Merge commits with several parents |
| D19 | A branch can hold only the files it needs | Every file shown, content fetched when opened |
| D20 | A branch can take files from another branch | Copying files by hand |
| D21 | One host owns a live workspace | Mount one writable tree from every host |
| D22 | Use one file API over a Unix socket or mutual TLS | Starting a sandbox for each file operation |
| D23 | Share one view with VM clients over vsock | One shared writable guest disk |

## D1. One local store uses Btrfs or reflink-enabled XFS

Decided. Replaces the Btrfs-only store.

Context: Eight to sixteen agents edit, build and test. The host needs a live directory for each view and a recoverable project tree with its Git state. A disposable guest disk has a different lifetime (D2).

Decision: Detect the filesystem of `--store` at startup. Use [subvolume snapshots](https://btrfs.readthedocs.io/en/latest/btrfs-subvolume.html) on Btrfs and [per-file reflinks](https://man7.org/linux/man-pages/man2/ioctl_ficlone.2.html) on XFS. Reject XFS without reflink support. Keep the same requests, history and merge rules on both. Use a separate store and daemon per volume.

Alternatives:

- OverlayFS above XFS adds a writable layer. A checkpoint still needs a stable version of that layer and its lower tree.
- [Thin snapshots below XFS](https://docs.kernel.org/admin-guide/device-mapper/thin-provisioning.html) capture a whole logical device. Each view needs a volume and pool management. See the [comparison](bench-comparison.md#recommendation).

Consequences: Btrfs snapshots share metadata and data initially. XFS shares file extents and creates each directory entry and inode. A large tree can keep writers paused while XFS walks it. Keep build paths explicit (D9). An administrator must protect XFS checkpoint directories from edits. The daemon exports only live views.

```text
decision D1
  at src/sys.zig "pub fn filesystem"
  at src/store.zig "try xfs.requireReflink(fd)"
  at src/xfs.zig "pub fn snapshotAt"
  at bench/src/agentfs_bench/compare.py "def trials"
```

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

Consequences: An unknown large folder is kept until the policy file names it. The daemon does not look for the folders of known languages yet, so today it drops only what the policy names. `discard` takes a last checkpoint before it deletes a view, and only `forget` deletes a state for good.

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

## D8. A view is a native writable tree

Decided. Extends the Btrfs snapshot design to XFS (D1). The first draft used OverlayFS over Btrfs.

Context: Each agent needs its own version of a workspace without a full copy. The first draft stacked a writable overlayfs layer per agent on a shared read-only subvolume, so that agents share the page cache of files they all read and the layer lists what changed. We ran both mechanisms through the same checks and benchmark.

Decision: Use a writable Btrfs snapshot or an XFS tree of reflinked files. Branches include current build output. Restores come from a retained checkpoint. Compare branches through their common start (D17).

The following evidence compares the earlier Btrfs candidates. The inode collisions depend on Btrfs subvolume numbering.

Alternatives:

- overlayfs over subvolumes: it fails in two ways on Linux 6.18.
  - Two unrelated files can report the same device and inode number, because each subvolume numbers its files independently. `cp` then refuses with "are the same file", and any other program that compares files this way can be wrong too. `xino` and `redirect_dir` do not change this.
  - Renaming a folder from the layer below fails with EXDEV unless `redirect_dir` is on, which needs real root.
- A plain copy that shares blocks: correct, but a checkpoint of a web app with 17,000 files takes 670 ms instead of 2 ms.
- A kernel module, as in YoloFS (arXiv 2604.13536): it has to follow every kernel release.
- A FUSE file system: BranchFS reaches 19% of native read speed, or 82% with passthrough for file data only.

Evidence: medians of `bench/bench.toml` with 8 agents in the test VM (Linux 6.18, 8 CPUs).

| | overlayfs, two layouts | snapshots |
| --- | ---: | ---: |
| Rust build, all agents at once | 5.4 to 5.5 s | 5.6 s |
| Web build, all agents at once | 1.4 to 1.5 s | 1.5 s |
| Checkpoint with a full build folder | 2 ms | 2 ms |
| Page cache when all agents read one 160 MB `node_modules` | 0.2 GB | 1.7 GB |

Consequences:

- Memory is the price. Snapshots do not share the page cache, so it grows with each agent that reads the same files.
- The page cache is shared only for files that are the same inode in every sandbox. D15 says how dependencies get there.
- `btrfs send` needs root, which the daemon has.
- The overlay candidates stay in `bench/` with their faults listed in `KNOWN_LIMITS`. If a later kernel fixes them, the checks fail and this record can be looked at again.

```text
decision D8
  at bench/tests/test_candidates.py "KNOWN_LIMITS"
  at bench/src/agentfs_bench/candidates.py "class Snapshots"
  at src/btrfs.zig "pub fn snapshot"
```

## D9. Build paths travel with a branch and stay out of history

Decided. Replaces mandatory Btrfs subvolumes with a path policy shared by both stores.

Context: A checkpoint should not keep build output, because it would hold the disk space of every old build.

Decision: A branch includes build output. A restore starts with empty build directories. Btrfs skips nested subvolumes during capture, so a branch snapshots them separately. XFS skips configured paths in the checkpoint walk. For an XFS branch, clone the entire live tree once while paused, then derive its checkpoint from the private clone after thaw. This preserves hard links across a build boundary in the new view.

Alternatives:

- Delete build folders from the checkpoint: the time grows with their size, and on overlayfs the old build folder of the layer below shows through, beside a newer lockfile.

Consequences: List build paths when creating the workspace. On Btrfs the daemon creates a subvolume where the path is free or empty. XFS uses ordinary directories.

On Btrfs a tool can delete a build subvolume and make an ordinary folder. The daemon does not swap that one, because running programs hold it open. It takes the checkpoint with the folder and deletes it from there after the sandboxes run again, which costs time but no pause.

Moving across Btrfs subvolumes requires a copy. On XFS a same-mount rename can cross this boundary.

## D10. A checkpoint pauses the sandbox

Decided.

Context: btrfs writes out one file after another before it takes a snapshot. A process that keeps writing meanwhile can leave a snapshot that holds a later write without an earlier one, and in 3 of 1,600 checks a write that had returned was missing.

Decision: Stop all writers, capture the tree and thaw. In 4,800 Btrfs checks with paused writers nothing was missing or out of order. A per-file XFS clone needs a stable source until the entire walk finishes.

Alternatives:

- Snapshot between two tool calls without a pause: background processes keep writing.
- `syncfs` before the snapshot: no returned write was missing, but the order between files still broke, and it writes out the data of every other agent.

Consequences: The daemon freezes registered cgroup v2 writers (`attach`). The application must stop other writers first, including file services and VM clients, and wait for their requests to finish. Freezing a VMM alone leaves host-side I/O outstanding. The guest tests stop the clients and broker before capture. Live coordinated draining remains future work.

## D11. A merge happens in a branch first

Decided. Replaces writing merged files straight into the parent. An earlier version of this record asked for a new merge after any change in the parent.

Context: The parent's agent may be working. A merge that fails halfway would leave it with a mix.

Decision: The parent's state is merged into the child, where it can be built and tested. Then the daemon pauses the parent, takes a checkpoint, writes the changed paths and resumes it. If the parent has changed one of the same files since, the child has to take that in first (D18).

Alternatives:

- Switch the parent to the merged snapshot: every sandbox needs a new mount, and running processes keep the old one.

Consequences: Programs in the parent see files replaced, as after `git pull`.

## D12. Git merges a .git folder

Decided. An earlier version of this record fetched the child's commits into the parent's repository.

Context: The references, the index and the objects in a `.git` folder only fit together as a whole. Merging them file by file can break the repository. Most workspaces have no `.git`, so git cannot be the general mechanism.

Decision: A repository is one unit. When only one side changed it, the other side gets its files like any others. When both did, git merges the two in the child, as a merge step on copies (D13). `docs/repositories.md` has the rules for each part.

- HEAD of the child ends at a commit that contains the commits of both sides. The files have the changes of both, so with any other commit git would show the work of one side as undone.
- When the commits clash, the child is in the middle of a merge, as after `git merge`, and `.git` is a conflict.
- No commit gets lost. One that does not come together with the others gets a name of its own in the child.
- The files of the project are merged one by one like all files, so uncommitted changes come along. A file that both sides had committed gets the version of the new commit. git follows files with a new name and knows common commits from after the last common checkpoint, so its result can differ from that of the daemon.
- When git cannot merge a repository, nothing is written. A rule without a command for `.git` (D13) leaves the merge to an agent or person.

Alternatives:

- Treat it as ordinary files: indexes, packs and references would conflict or mix.
- Fetch the child's commits into the parent and merge there: commits that clash would stop the agent of the parent. D11 merges in the branch first.
- Run `git merge` in the child itself: it refuses when a file that it has to change has uncommitted changes, the sandbox stands still while it runs, and the hooks and settings of a repository can start any program.
- `git rebase`: every commit of the child gets a new ID, and each can clash again.

Consequences: The history has merge commits such as `Merge branch 'main' of main@12`. The daemon needs git in its `PATH`.

```text
decision D12
  at src/repository.zig "pub fn layOut"
  at src/git.zig "fn mergeHead"
  at src/merge.zig "fn decideRepository"
  at bench/tests/test_git.py "def test_commits_of_both"
```

## D13. Merge steps are programs chosen by path

Decided.

Context: Workspaces hold tables, sheets, documents and images as well as code.

Decision: AgentFS finds the paths changed on both sides and calls a merge step for each, chosen by a rule on the path. The step gets three versions and returns a merged file or a description of the conflict. For `diff` it gets two and describes the difference. AgentFS ships steps for text by lines, JSON, YAML and TOML by keys, and CSV by rows. The application adds its own for other formats.

- A rule is a path pattern and a command. The command has the placeholders of git's merge drivers, so a driver written for git works here. A rule without a command leaves the file to an agent or person.
- The step for text is `git merge-file`. It joins changes in different lines.
- The steps for data files are a part of this program. They run like any other step, and `docs/data-files.md` has their rules. git uses the same steps for the files in commits (D12).
- The programs work on copies while the sandboxes go on. Their input comes from agents, so they run as `nobody`, without network and with all else read-only.

Alternatives:

- One text merge for everything: it breaks sheets and other binary formats.
- Parsers inside the daemon: a fault in one would have the rights of root.
- mergiraf for data files: it merges many languages by their syntax trees. Of 806 random JSON documents whose result is clear from their values, it merged 23 with a real conflict without a word and wrote wrong values into 1. `git merge-file` found a conflict in 205 that have none. With 814 TOML documents it was 47, 4 and 257, and with 806 YAML documents 13, 1 and 186. The step here had none of these faults.

Consequences:

- A binary file without a step is a conflict when both sides changed it.
- Two changes in different lines can still be wrong together, such as a new name for a function and a new call by its old name. `rebase` lists the merged files, so that somebody builds and tests them before the merge.
- A file that changes while its program runs is merged again. After three times it is a conflict.
- Other requests for the view, and `forget` in its workspace, wait until the programs have ended.

```text
decision D13
  at src/steps.zig "pub const Rule"
  at src/runner.zig "fn isolate"
  at bench/tests/test_steps.py "def test_rules"
  at src/keys.zig "fn mergeEntries"
```

## D14. Folders of a live workspace can go idle

Proposed. The first draft put aside whole branches only.

Context: A workspace in use for weeks never goes idle as a whole, but most of its intermediate files are not used again.

Decision: The unit that goes idle is a folder or a branch without access for some time. Its files are packed with strong compression and come back when a process opens them or an agent asks.

Alternatives:

- Whole branches only: the workspace in use would only grow.

Consequences: The daemon has to know when a folder was last used. How files come back is open, see `docs/architecture.md` (Open questions).

## D15. Agents link dependencies from one package store

Decided.

Context: Snapshots do not share the page cache (D8), so installed packages are held in memory once per agent. Linux shares the cache only for files that are the same inode in every sandbox.

Decision: Each workspace has one package store, mounted at the same path in all its sandboxes. The dependency folder in a view holds links into it: pnpm with `enableGlobalVirtualStore: true`, uv with `UV_LINK_MODE=symlink`. Cargo already reads crate sources from one `CARGO_HOME`.

Alternatives:

- Installed packages in each view: the default of pnpm and uv, which clone files on btrfs. Every agent then has its own copy in memory.
- One dependency folder mounted read-only: agents cannot add a package, and Vite fails because it writes to `node_modules/.vite-temp`.

Evidence: 8 snapshot views in the test VM (Linux 6.18, pnpm 12.9, uv 0.13), every agent reading all its packages.

| Page cache for 8 agents | cloned into each view | linked from one store |
| --- | ---: | ---: |
| pnpm, a React app | 1.7 GB | 0.2 GB |
| uv, openpyxl, pandas and pyarrow | 2.4 GB | 0.4 GB |

With pnpm, all 8 agents added packages at the same time and none changed the packages of another view. `pnpm store prune` from another project broke no view.

Consequences:

- An agent that edits a file inside an installed package changes it for every agent of the workspace. A store therefore never crosses workspaces.
- `uv cache clean` in one sandbox breaks the Python environment of every view, and `uv sync` does not notice; `uv sync --reinstall` repairs it. `uv cache prune` did no harm in our test. Sandboxes need a guard against `clean`.
- A checkpoint holds links, not packages. Restoring an old one can need a package that the store no longer has, and then an install.
- A read-only store works for pnpm builds, but nobody can add packages. uv refuses even an unchanged `uv sync`.
- Tools that do not follow links out of the project folder may fail. Only Vite, TypeScript and Python imports were tried.

## D16. The folders of the store are the only record

Proposed.

Context: A crash between a snapshot and a note about it elsewhere would leave the two in disagreement.

Decision: The final directory name publishes a view or checkpoint. The daemon stages incomplete trees under `.copy-` or `.new-` and retires them under `.old-`. A plain Btrfs snapshot can appear in one step. XFS syncs a retained tree before rename and syncs the parent directory before acknowledgement. Facts such as the note, the time and the base are attributes on the view, which the snapshot copies. Their names start with `trusted.`, so only root outside a container can read or change them.

Alternatives:

- A database beside the store: a second record that has to be repaired after each crash, and that a copy of the volume can miss.

Evidence: `test_killed_daemon` kills the daemon 40 times while 6 agents work. After each restart every answered request is in effect and nothing unfinished is left.

Consequences: Listing reads one attribute per view or checkpoint. A copy of the store must keep `trusted.*` attributes, which `btrfs send` does.

```text
decision D16
  at src/store.zig "fn recover"
  at bench/tests/test_daemon.py "def test_killed_daemon"
```

## D17. Every checkpoint lists its changes

Proposed.

Context: People and agents need to see what a branch changed. A diff and a merge need the same answer.

Decision: The daemon keeps a log per view with one entry per checkpoint: the files added, changed, moved and deleted since the checkpoint before, the time, the note, and who did it, as the application names them. An entry stays when its checkpoint or the view is deleted. After answering, the daemon runs `btrfs send` without file data or scans XFS trees using saved file identities, attributes and contents. XFS records source identities under `trusted.agentfs.origin` so cloned inodes can be matched across moves. The net change between two checkpoints of a view is the sum of the lists between them. Two branches are compared through the parent's checkpoint that both started from. `diff` says what each side changed and which files both changed.

Alternatives:

- Comparing folders when asked: a walk over both folders takes 4 s for 1,000,000 files.
- Let btrfs compare two branches directly: it is wrong. Both branches give their new files the same inode numbers. With btrfs's own `receive`, 15 of 150 such comparisons gave a wrong result without an error and 56 failed. Against its own earlier state a view was right in all 150.
- Compare only the first and the last checkpoint: when a file moved in one step and an editor saved it through a new file in a later one, the two ends show a deleted and a new file.

Evidence: median time of a Btrfs list in the test VM (Linux 6.18, 8 CPUs), after the sandboxes run again.

| Files changed | 17,000 files | 200,000 files | 1,000,000 files |
| --- | ---: | ---: | ---: |
| 1 | 0.4 ms | 1.1 ms | 1.6 ms |
| 100 | 23 ms | 72 ms | 92 ms |
| 1,000 | 133 ms | 333 ms | 547 ms |

8 agents that wrote 20 files per checkpoint were as fast with lists as without, and within 1% when they wrote without a pause. In `test_random_work`, every list turns the files of one checkpoint into those of the next. With 17,000 files, a `diff` took 22 ms when 100 files had changed since the last checkpoint, and 252 ms when it added up 1,000 checkpoints of 20 files each.

Consequences:

- The first checkpoint of a workspace has no list, because nothing was saved before it. After that a view without a parent always keeps one, so the next list has a start.
- After 100,000 new files in one step the list takes 4 s. Requests that need the list and the next request on the same connection wait for it.
- A file with two names (a hard link) is listed as two files. btrfs reports about 4 KiB of names per file. When a changed file has more, the checkpoint gets no list, and the daemon logs an error.
- In a shared view (D6) a list covers all its agents together.
- A new file in the place of a deleted one counts as the same file with new content, because editors save like this. So does a new link, because no program can change one in any other way. A file that is deleted and comes back at another path in a later step counts as a new one.

```text
decision D17
  at src/changes.zig "pub fn compare"
  at src/changes.zig "const XfsScan"
  at src/log.zig "pub fn write"
  at src/diff.zig "pub fn diff"
  at bench/tests/test_changes.py "def test_random_work"
```

## D18. A branch has one base that a rebase moves

Decided. It changed one rule of D11.

Context: The parent moves on while an agent works in a branch, and several branches want to go into one parent.

Decision: A branch has one parent and one base, the parent's checkpoint it last took in.

- `rebase` compares each file in three states: the base, the branch and the parent's newest checkpoint. It writes what the parent changed into the branch and moves the base. When it names another branch, that one becomes the parent.
- The place, the content and the attributes of a file count separately, so one side can rename a file and the other edit it. A deleted folder stays when the other side put something into it. Two folders that get the same name become one, unless the branch has both.
- `merge` writes only what the branch changed into the parent. It pauses the parent and takes a checkpoint of it first. Each parent takes one merge at a time.
- The branch then gets what else the parent changed, so both hold the same files, and the parent's new checkpoint becomes the base.
- `merge` asks for a rebase first only when a file would come out that neither side has. That takes a change of the same file on both sides, or a folder that one side deleted and the other still uses.
- A file that both sides changed goes to its merge step (D13). Without a result the branch keeps its own version, and the three versions lie in a folder for the agent or person of D4. `merge` refuses until every such file has an answer. An answer holds for the three versions it was made from, so changes to other files do not undo it.

Alternatives:

- Merge commits with several parents, as in git: two branches can then have several common starts, which have to be merged themselves first.
- Another rebase after any change in the parent, as D11 had it: the parent moves while a branch is built and tested. In measurements of feder-cr/git-ai, 50 agents that raced for one branch needed 28 attempts for each change that got in, and 1 with a queue.
- Move each checkpoint of the branch by itself, as `git rebase` does with commits: the same conflict can come up at every step.

Evidence: `test_random_rebases` lets agents work in a parent and its branches, rebases these, also onto another parent, and compares every file with what a simple model says. In 320 such histories, all 2,032 rebases that the model covers gave its result. In 90 more with text that several views edit, it covered 552 rebases with 92 files that git merged, and all gave its result. `test_random_merges` adds merges. In 80 histories, all 804 merges that the model covers left the branch and the parent with the files it gave, and 217 of them went into a parent that had changed other files meanwhile. The model also gave a reason for each of the 476 refusals it covers.

Consequences:

- The parent can hold a combination of files that nobody built. With `strict`, a merge only goes into a parent without changes that the branch does not have.
- When a crash or a full disk stops a merge between the two, the parent has the changes and the branch keeps its old base. The next rebase finds the same changes on both sides, which is no conflict.
- Merged files get the time of the merge. With their older times, `make` and `cargo` kept the old build output without a message.
- The checkpoints of a branch stay as they are when it is rebased. A rebase takes one before and one after it, and the first is the way back.
- A folder in conflict has no copies of its versions. They are in the checkpoints.

```text
decision D18
  at src/rebase.zig "pub fn rebase"
  at src/rebase.zig "pub fn merge"
  at src/merge.zig "pub const Merge"
  at src/conflicts.zig "pub fn resolve"
  at bench/tests/test_rebase.py "def test_random_rebases"
  at bench/tests/test_merge.py "def test_random_merges"
```

## D19. A branch can hold only the files it needs

Decided.

Context: A workspace can hold many thousand files when a branch needs a few. A full branch takes 23 ms and no disk space, but an agent that searches it pays for every file. After 8 agents had each searched 200,000 files, the file cache held 5.4 GB and the kernel 2.0 GB more. With 100 files each it was 9 MB.

Decision: `branch` takes an optional list of files and folders. The view then holds clones of these only, and the answer says what it left out. `widen` adds more from the same base. A file that is not there counts as unchanged, never as deleted. `rebase` brings in only what changed on the chosen paths. A new file whose path is taken in the parent is a conflict. A full branch stays the default.

Alternatives:

- Every file shown, content fetched when opened, as in Google's CitC and Meta's EdenFS: it puts FUSE into the path of every read (D8).
- Mount only some folders of a full branch: a file cannot be moved from one to another, and a file mounted by itself cannot be saved by editors that replace it.
- Show everything and allow writes to some paths: that is rights per path (D3).

Consequences:

- Most builds need the whole workspace. To test a sparse branch, open a full one and rebase it onto the sparse one.
- An agent that misses a file can make one up (arXiv 2608.16630), so the application has to pass on what was left out.
- Cloning takes 38 ms for 1,000 files. For many thousand files a full branch is faster.
- Git reports the missing files as deleted, so `.git` is left out unless it is named.

## D20. A branch can take files from another branch

Proposed.

Context: An agent in one branch can need a few files that another branch has changed, before that branch is merged. `rebase` onto the other branch brings everything it did.

Decision: `take` brings the other branch's changes on chosen paths into the branch, from its newest checkpoint. Files that both branches changed go through a merge step, as in a rebase. A sparse branch (D19) holds these paths from then on. The change log keeps for every file the checkpoints its versions come from, across branches.

- When the other branch changes the file again and is merged, the newer version comes in with the next `rebase` without a conflict.
- `merge` refuses to carry a file into the parent that another branch has not merged yet, unless the request says to take it along.

To read a file of another branch without taking it, open the folder of that branch's checkpoint.

Alternatives:

- Copying files by hand, as `git checkout BRANCH -- FILE` and `jj restore --from` do: nothing remembers the source. The next change of the other branch is then a conflict in a file this branch never edited, and unfinished work can reach the parent unnoticed.

Consequences: Perforce keeps such a record for each file as well. A checkpoint that a version comes from can be forgotten; then a merge falls back to an older common version, which can bring a conflict that was not needed.

## D21. One host owns a live workspace

Decided for multi-host deployments. Replication and failover are planned.

Context: A build opens thousands of small files. Forking the same project for several agents should keep those operations local. The host application also needs the files while no VM is running.

Decision: Distribute whole workspaces across hosts. Route file requests and place VMs with the current owner. Several agents may edit one view on that host (D6). Keep the working tree, Git state and build activity on local storage. Replicate immutable checkpoints to S3-compatible storage in the background.

- Upload missing content under immutable names within a workspace. Verify the objects before publishing the manifest. Include paths, content identifiers, modes, links, Git state, history and base references. A build folder needs its policy entry only (D5).
- Track the newest locally saved and newest remotely recoverable checkpoints separately. Advance the remote pointer conditionally against its previous generation. A retry cannot replace a newer generation or publish a partial tree. See [S3 conditional writes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html).
- A coordinator assigns an increasing ownership generation. Before another host takes writes, revoke the old host's ability to serve or publish them. Fail closed on loss of ownership. Restore only verified manifests and start new clients on the new owner.
- Keep all objects referenced by retained manifests, pinned bases and active transfers. A local forget alone cannot authorize removing shared remote content.

Alternatives:

- Mount one writable tree from every host: [CephFS coordinates client caches](https://docs.ceph.com/en/latest/cephfs/posix/), but its [writable subvolume clones](https://docs.ceph.com/en/latest/cephfs/fs-volumes/) copy data asynchronously. Revisit this when clients need concurrent direct mounts across physical hosts.
- Use synchronously replicated block storage under the owner when an acknowledged checkpoint must survive immediate loss of that host. Measure the extra commit latency and still fence the old owner.

Consequences: With asynchronous replication, losing a host can lose changes since the last published manifest. Uploading file contents without a manifest does not make a checkpoint recoverable. Recovery time includes downloading and reconstructing the tree. Each host still uses the local store layout in D16.

## D22. Use one file API over a Unix socket or mutual TLS

Decided.

Context: Agents inspect and edit project files between builds. Starting a guest for a directory listing makes these requests depend on VM capacity.

Decision: One long-running process serves one view as its unprivileged owner. Local applications speak HTTP/1.1 over a private Unix socket. A remote application can opt into the same routes over mutually authenticated HTTPS. The privileged workspace daemon keeps a separate Unix socket. D3 remains the application’s responsibility.

Alternatives:

- Starting a sandbox for each file operation adds image setup, boot and teardown. Keep execution in the sandbox.
- Giving a file client the control socket would let it modify other workspaces.

Consequences: Reuse connections for small requests. Use revision preconditions on destructive operations. Direct editors in a mounted view do not share the API writer lock. Before a checkpoint, pause or stop the service and all other writers (D10). See [File API](fileapi-usage.md).

```text
decision D22
  at fileapi/server.go "func serve("
  at fileapi/http.go "var operations"
  at fileapi/files.go "func (v *view) mutate"
  at fileapi/paths_linux.go "func openBelow"
  at fileapi/agentfs-files@.service "RestrictAddressFamilies=AF_UNIX"
  at fileapi/managed.conf "ConditionPathIsMountPoint="
  at fileapi/server_test.go "func TestUnix("
```

## D23. Share one view with VM clients over vsock

Proposed for deployment. Tested with Kata on QEMU and Cloud Hypervisor alongside standalone Firecracker.

Context: The host and both guests need live project files, one Git index and compatible file locks. Each guest can discard its system disk.

Decision: Keep one writable directory on the host. Export just that view through `viewfs`. A guest mount helper forwards Linux FUSE messages over vsock. Host tools can use a Unix socket mount or the [file API](fileapi-usage.md). The host kernel arbitrates access to the underlying files. See [Guest mounts](viewfs-guests.md).

Alternatives:

- A shared writable block device would give independent kernels their own filesystem state for the same blocks. The daemon also needs direct access to the project.
- [Virtio-fs](https://docs.kernel.org/filesystems/virtiofs.html) uses the FUSE protocol over virtqueues. Kata read 4 KiB faster over this path in all four [mount tests](viewfs-guests.md#mount-measurements). With virtiofsd 1.14.0 and `cache=never`, both `lockf` and `flock` let the guest take a lock that the host held exclusively. Use the broker for shared writers that need these locks.
- NFS needs a guest network path and a client. The pinned guest kernel has `CONFIG_NFS_FS` disabled.

Consequences: Bind the broker to the QEMU guest CID or the per-VM Cloud Hypervisor or Firecracker socket. Stop admitting clients before reassigning an endpoint. A disconnected session releases advisory locks. Git lockfiles persist and need explicit recovery. Stop external writers before capture (D10).

```text
decision D23
  at viewfs/viewfs.c "static bool allowed"
  at viewfs/session.c "FUSE_POSIX_LOCKS | FUSE_FLOCK_LOCKS"
  at viewfs/mount.c "int mount_view"
  at bench/guests.py "def project"
  at bench/guests.py "def kata"
  at bench/guest.py "def native_probe"
  at scripts/guest-image.sh "guest.ext4"
```
