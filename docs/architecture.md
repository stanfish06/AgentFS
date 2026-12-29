# Architecture

How the parts of AgentFS fit together. The reasons behind each choice are records in `docs/design.md`; this file says what exists and how it connects.

One Linux host serves live views, branches, checkpoints, comparisons and merges. The application can edit files through a long-running service or mount a view in a sandbox. Workspace rights, events, quotas, coordinated live VM checkpoints and multi-host replication are planned.

## Scope

AgentFS is a file system layer for the sandboxes that AI agents work in. An application asks it for a view of a workspace for each sandbox. Agents branch, checkpoint, look back and merge through tools of that application. A workspace can hold any kind of file: tables, sheets, reports, images, code, installed packages and build output. It can live for weeks.

Not covered: process memory (D2), network effects, and isolation of the sandbox itself. Two other projects are called AgentFS, one by Turso and the system of arXiv 2612.33321. This project is neither.

| Term | Meaning |
| --- | --- |
| Workspace | A named line of work with its own rights, a main view and any number of branches |
| View | The folder one or more sandboxes work in |
| Branch | A view that starts from the state of another view |
| Checkpoint | A saved version of the project and Git state, excluding configured build output |
| Build folder | Output that a build can recreate, such as `node_modules` or `target` |

## Deployment

One Linux host runs the application, daemon and 8 to 16 agents. The workspace lives on the host through VM restarts. Every client of one view gets the same project and Git files. The system disks are disposable (D2). The multi-host proposal keeps one active owner per workspace (D21).

```mermaid
flowchart LR
    app["application"] -->|private control socket| daemon["agentfs as root"]
    daemon --> store[("Btrfs or XFS store")]
    store -->|live view| view["one directory"]
    app -->|Unix socket| files["agentfs-files"]
    remote["remote client"] -->|optional mutual TLS| files
    files --> view
    local["host tools"] -->|Unix socket| broker["viewfs"]
    kata["Kata on QEMU"] -->|FUSE over vsock| broker
    clh["Kata on Cloud Hypervisor"] -->|vsock to Unix socket| broker
    fc["Standalone Firecracker"] -->|vsock to Unix socket| broker
    broker --> view
```

Mount only the selected view into a sandbox, conventionally at `/workspace` (D23). Local file operations need neither the broker nor a VM (D22). The application controls when to start execution and when to stop writers.

## Modules

| Module | Stack | Owns |
| --- | --- | --- |
| `src/` | Zig | The daemon, its command line client and the system calls below them |
| `bench/` | Python and Zig | The comparison of mechanisms, the checks behind D8 to D10 and the tests of the daemon |
| `viewfs/` | C and Linux FUSE | Mount helper and file service for one view |
| `fileapi/` | Go | View-scoped file operations over Unix sockets and optional HTTPS |

## Contracts

| Boundary | Defined in |
| --- | --- |
| [File requests](fileapi-usage.md) | `fileapi/http.go` |
| [Guest mounts](viewfs-guests.md) | `viewfs/viewfs.c`, `viewfs/session.c` |
| Requests to the daemon | `src/server.zig` |
| Folders of the store | `src/store.zig` |
| `bench-driver` command line, used by the Python code | `bench/driver.zig` |
| Benchmark options | `bench/src/agentfs_bench/config.py` |

A management request is one line of JSON on a Unix socket, and so is its answer: `{"ok":true,"result":...}` or `{"ok":false,"error":"UnknownView"}`. An error can also name the `view`, the `path` or the `folders` that it is about, and give the reason in `message`. What an `ok` answer reports is on disk. A connection is answered in order; open several to work in parallel.

| `op` | Fields | Does |
| --- | --- | --- |
| `create` | `workspace`, `uid`, `gid`, `build` | Creates a workspace with the empty view `main`. `build` lists its build folders |
| `rules` | `workspace`, `rules` | Sets which program merges which files (D13), for example `[{"path":"*.list","run":["sort","-u","-o","%A","%A","%B"],"seconds":5}]`. Lists the rules when there are none in the request |
| `workspaces` | | Lists workspaces |
| `views` | `workspace` | Lists views with their folder, base checkpoint, number of conflicts and sandboxes |
| `attach`, `detach` | `workspace`, `view`, `cgroup` | Says which processes work in a view, so a checkpoint can pause them |
| `checkpoint` | `workspace`, `view`, `note`, `by` | Saves the state of a view |
| `checkpoints` | `workspace`, `view` | Lists the saved states of a view |
| `log` | `workspace`, `view`, `last` | Lists what each checkpoint changed in number, who took it and when. With `last` only the newest ones |
| `diff` | `workspace`, `view`, `with` | Lists what each of two branches changed since the checkpoint that both go back to, and the files that both changed. Compares with the parent unless `with` names another view. Both can also be checkpoints |
| `branch` | `workspace`, `from`, `view`, `by` | Opens a new view with the state and build output of `from` |
| `rebase` | `workspace`, `view`, `onto`, `by` | Takes the newest checkpoint of the parent into a view. `onto` names another view as the new parent, but not one that goes back to this view. Says what changed in the view, which files a program merged and which are in conflict |
| `merge` | `workspace`, `view`, `note`, `by`, `strict` | Writes the changes of a view into its parent, and then what else the parent changed into the view. Says what changed in each. Can ask for a `rebase` first, with `strict` after every change in the parent |
| `conflicts` | `workspace`, `view` | Lists the files that the last rebase could not decide, for each a folder with its versions, and what the merge program said |
| `resolve` | `workspace`, `view`, `path` | Settles the conflict of one path, or all without `path`. What the view holds now is the answer |
| `restore` | `workspace`, `checkpoint`, `view` | Opens a new view with a saved state |
| `discard` | `workspace`, `view`, `by`, `force` | Takes a last checkpoint, then deletes the view. With `force` also when no checkpoint can hold it or its files are half written |
| `forget` | `workspace`, `checkpoint` | Deletes a checkpoint for good, unless a view goes back to it or it is the last one of a view without a parent |

`by` is the person or agent behind the request, as the application names them.

Planned: grant, widen, take, put aside, subscribe.

The application mounts the folder of a view into the sandbox itself. A restore never changes a view that is in use; the application moves the agent to the new view.

## Storage

A store occupies one filesystem. The daemon checks the type at startup (D1). Directory names and attributes record the state (D16). The branch operation captures the parent and opens a writable tree. Restore opens a new view from a checkpoint (D8).

| Operation | Btrfs | XFS with reflinks |
| --- | --- | --- |
| Capture | Read-only subvolume snapshot | Walk into a private tree, clone file extents, sync and rename |
| Build paths (D9) | Nested subvolumes copied separately on branch | Ordinary directories included on branch and skipped on checkpoint |
| Compare (D17) | Send stream without data within one history | Scan identities, bytes and attributes |
| Protection | Kernel read-only snapshot | Root-only store, no checkpoint exports |

```mermaid
flowchart LR
    lead["main + build"] -->|branch| child["branch + build"]
    lead -->|checkpoint| ck["project + .git"]
    ck -->|restore| old["new view with empty build paths"]
```

- Checkpoints: kept until `forget`. Planned: every step for the last hours, fewer with age.
- Change log: one file per checkpoint in `log/VIEW` with the files it changed (D17). It stays when the checkpoint or the view is deleted. A rebase adds a second list with everything that sets the view apart from its new base.
- Conflicts: a folder in `conflicts/VIEW` for each file that a rebase could not decide, with the versions `base`, `own` and `their` as clones. A version `merged` is there when a program merged a part. `resolve` deletes the folder.
- Copies for merge programs: in `steps/VIEW` while a rebase runs them.
- Build folders: kept while a branch is in use. Planned: dropped when it goes idle.
- All other files: stay recoverable (D5). Packing idle files is planned (D14).
- The Btrfs test volume uses Zstandard level 1. The XFS test volume uses no compression.
- Per-view quotas are planned.

Planned shared compile caches (sccache, ccache) and package stores (pnpm, uv, cargo) are one folder per workspace, mounted writable into its sandboxes, so agents use each other's results live. Views link to the package store instead of holding packages, which also keeps one copy in memory (D15). Every view is mounted at the same path in its sandbox, because build tools store absolute paths. An agent can put a wrong result into a shared cache, so a cache never crosses workspaces.

## Flows

### Checkpoint

```mermaid
sequenceDiagram
    application->>application: stop external writers and drain calls
    application->>daemon: checkpoint view
    daemon->>sandboxes: freeze attached cgroups
    daemon->>store: snapshot or clone project and Git
    daemon->>sandboxes: thaw
    daemon->>store: finish and sync checkpoint
    daemon->>application: checkpoint name
    daemon->>log: files changed since the checkpoint before
```

The pause is explained in D10. On Btrfs, when a tool has replaced a build subvolume with an ordinary one, the daemon deletes that from the checkpoint after the thaw (D9). Planned: a step that changed nothing makes no checkpoint.

### Rebase

```mermaid
sequenceDiagram
    application->>daemon: rebase child
    daemon->>store: list the changes of both since the base
    daemon->>child: freeze, checkpoint
    opt both changed the content of a file, or a git repository
        daemon->>child: thaw
        daemon->>merge programs: base, own, their
        merge programs->>daemon: merged files
        daemon->>child: freeze, checkpoint
    end
    daemon->>child: write what the parent changed
    daemon->>child: checkpoint, thaw
    daemon->>application: files changed, merged and in conflict
    application->>child: settle the conflicts
    application->>daemon: resolve
```

A file has a place, a content and attributes. A part that one side changed is taken from that side (D18). When both changed the content, a program tries to merge it (D13): the one that the first fitting rule of the workspace names, or else a merge by keys for JSON, TOML, YAML and CSV (`docs/data-files.md`) and `git merge-file` for other text. Where that fails, or both changed the place or the attributes, the child keeps its own version and the file is a conflict. The next rebase or merge waits until each conflict is settled.

When both sides changed a git repository, git merges it as a whole (D12). `.git` is then one of the merged files, or a conflict when the commits clash. `docs/repositories.md` says what comes out and what to do.

The sandboxes go on while the programs run. What changes meanwhile is merged again, at most three times in one rebase. After that a file is a conflict, and a repository ends the rebase with `GitBusy`.

Only what the parent has saved comes along. A file with new content is a new file, so a program that has the old one open keeps it, as after `git pull`. Build folders stay as they are. One whose place changes is dropped, and the next build makes it again.

### Merge

```mermaid
sequenceDiagram
    application->>daemon: merge child
    daemon->>child: freeze, checkpoint
    daemon->>parent: freeze, checkpoint
    alt a file would come out that neither side has
        daemon->>application: rebase first
    else
        daemon->>parent: write what the child changed
        daemon->>parent: checkpoint, thaw
        daemon->>child: write what the parent changed
        daemon->>child: checkpoint, thaw
        daemon->>application: files changed in each
    end
```

After a merge both hold the same files, apart from build folders, and the parent's new checkpoint is the base of the child. D11 explains why the child takes in the parent first when files clash, and D18 when they do.

The answer `RebaseFirst` means that somebody has to look at the result in the child before the parent gets it. Examples are a file or git repository that both changed, a file that got new content on one side and new permissions on the other, and a folder that one side deleted and the other put a file into. What the parent had not saved is saved then, so that the rebase sees it.

## Security and permissions

Only root and the user given with `--owner` can use the management socket. Both have full store access. Keep that socket away from file clients. Each broker worker runs as the view owner. A vsock CID identifies a runtime assignment, so retire its listener before reuse. The application decides for its agents until rights are built.

Planned: rights are per workspace (D3). The daemon checks them when it opens a view: without read there is no view, and with read only the view is a read-only mount. It records the person, agent and step of every commit and merge.

The daemon runs as root to freeze cgroups, manage trusted attributes and call `btrfs send`. It treats every path inside a view as hostile: `openBeneath` in `src/sys.zig` opens it without following links. Only root can enter the folders of the store; a sandbox sees the one view mounted into it.

On Btrfs an agent that creates a subvolume inside a view would lose its files from every checkpoint, because btrfs leaves nested subvolumes out. The daemon refuses the checkpoint with `NestedSubvolume` instead and names up to 10 of the folders. The same happens after a build folder is renamed. Delete the folder or move its files into an ordinary one; `discard` with `force` gives them up.

A merge program reads what agents wrote. It runs as the user `nobody`, without network, and sees no other process. It can write to its copies and to `/tmp`, which is empty at the start. All else is read-only. It gets 10 seconds unless its rule says otherwise, and all programs of one round get 120.

Git repositories are merged in the same way, by a copy of the daemon's program in `/tmp` that starts git. git gets its settings from the daemon and finds no hooks, because those of the repository could start any program.

The daemon can only pause what it knows. The application has to:

- attach a sandbox before its first process writes to the view;
- end every process of a sandbox before `detach` and `discard`, because later writes are lost;
- not run `docker pause` during a request, because the kernel keeps one switch per cgroup and the daemon would undo it.

## Observability

Planned events: merge finished, merge conflict, checkpoint, quota near and reached, folder put aside and brought back, access refused. Planned numbers: time of each checkpoint and freeze, disk used per view, checkpoints kept.

## Failure handling

- An operation of several steps undoes the finished ones when a later one fails.
- A rebase or merge that fails brings back the files from the checkpoint taken before it, and only then do the sandboxes go on. After a crash the next start does this. What needs space is written before the first file of the view changes, so a full disk leaves the view as it was.
- A merge writes the parent first. When only the child fails after that, the parent keeps the changes and the child stays as it was. The answer then has `"taken_in":null`, and a rebase brings the rest.
- When the files cannot be brought back, the sandboxes stay paused and requests for this view answer `HalfWritten`. Each of them tries again first. `discard` with `force` gives up the half written files and keeps the checkpoint.
- On XFS the daemon reserves 1 MiB in the store lock file to retire a checkpoint with `forget` even when the disk fills.
- A rebase or merge that would write into a repository where git is at work waits for up to 2 seconds. `GitBusy`, `GitUnfinished` and `GitFailed` leave both views as they were, and `docs/repositories.md` has the way out of each.
- A merge program that fails, takes too long or leaves no file makes the file a conflict, with the reason in its `message`. `git` has to be in the `PATH` of the daemon, or all text ends there and repositories answer `GitFailed`.
- When a sandbox does not freeze within 2 seconds, the checkpoint fails and every sandbox goes on. A process that waits for a dead disk does this.
- When the daemon dies, a sandbox can be left frozen. The daemon notes what it freezes before it does so, and thaws it at the next start. The service manager has to restart it.
- The next start deletes unfinished views and gives a checkpoint its number when a crash came before that. A workspace with a fault is logged and the others are served.
- A list of changes that a crash cut off is made again when it is needed. `forget` puts the lists made from a checkpoint on disk before it deletes that checkpoint.
- An answered request survives a crash of the daemon and a power loss, except the sandbox lists of `attach` and `detach`: the sandboxes are gone after a power loss too.
- Agents on one store share free space. A full volume can stop writes for all of them.

## Performance

Measure project work, branch time and checkpoint latency separately. See the [comparison](bench-comparison.md#recommendation) and [test commands](testing.md#benchmark).

| Measure | Proposed limit |
| --- | --- |
| Build in a view, against a plain folder | At most 10% slower |
| Branch of a workspace with 100,000 files | Under 1 s |
| Checkpoint | Under 100 ms |

At sixteen agents in separate views, the [measured p95](bench-comparison.md#project-measurements) for checkpoint replies was 66 ms on Btrfs and 1,282 ms on XFS. The two [100,000-file branches](bench-comparison.md#large-trees) took 7 to 10 ms on Btrfs and 14.7 to 14.8 s on XFS. For agents sharing one restore point, [send one request](bench-comparison.md#one-checkpoint-for-a-shared-view) after all writers stop.

In the earlier Btrfs run (`bench/bench.toml`, Linux 6.18 VM, 8 CPUs and 8 agents), builds on snapshots took as long as on a plain copy, the median checkpoint took 2 ms after a build and 16 ms while other agents rewrote tables, and after 1,000 checkpoints of one view a checkpoint took 2.4 ms instead of 1.9 ms. Through the daemon, 8 agents that each rewrote five files per step in a workspace of 17,000 files waited 8 ms per checkpoint, and 18 ms at the 95th percentile. A branch took 23 ms, because its name has to reach the disk before the answer. In the same workspace, a rebase took 29 ms when the parent had changed 1 file, 158 ms for 100 and 980 ms for 1,000. The sandbox stood still for 27, 150 and 606 ms of that. When git had to merge 1, 100 and 1,000 of the files, it took 44, 393 and 2,940 ms and the sandbox stood still for 30, 169 and 954 ms. A merge of 1, 100 and 1,000 changed files took 48, 219 and 1,106 ms, and the parent stood still for 23, 127 and 453 ms. Two weak spots showed up: memory for files that every agent reads (D8, D15), and writes by several agents into one view (D6).

Known risk: agents that force writes to disk queue on the volume's commit. arXiv 2612.33321 measured 1.6 s for the slowest 1% with 64 sandboxes on btrfs. With 8 agents we measured 11 ms.

## Open questions

1. How do sandboxes keep one agent from clearing or editing the package store that all of them use (D15)?
2. How do put-aside files come back: unpacked by the daemon when asked, or on first access through fanotify pre-content events (kernel 6.14)?
3. How does retention scale with the number of files and Git objects? An earlier Btrfs workload slowed from 40 ms to 129 ms at 4,800 checkpoints. The [small-tree comparison](bench-comparison.md#retained-history) recovered the first checkpoint after 5,032 on both stores and showed no steady increase.
4. Do agents see earlier states as a read-only folder or only through tools?
5. How should the broker and file API drain in-flight writes for a live checkpoint without stopping the VMs?
6. What do agents do to files in real runs? Nobody has published such recordings (arXiv 2612.31379).

## State models

The Workspace model follows a main view and one reusable child name. It explores every edit of a file, Git and build output with two checkpoint IDs, including restore, discard and forget. A branch keeps the build, a restore starts without it, and a live base cannot be forgotten. Here discard releases a base reference. The child’s own checkpoint history is outside this model.

```flow
model Workspace
handled New at src/store.zig "pub fn create"
handled RootOnly at src/store.zig "pub fn checkpoint"
handled WithChild at src/store.zig "pub fn restore"
```

Sessions interleaves the host, Kata and Firecracker on one path through two rename publications. An open descriptor may keep an earlier inode. Reopening selects the latest one. Disconnect drops the session’s advisory lock. An exclusive Git lockfile survives its writer, so a host cleanup action requires an abandoned lock. The advisory lock models one exclusive range on a separate, stable file.

```flow
model Sessions
handled Detached at viewfs/viewfs.c "static void reap"
handled Mounted at viewfs/session.c "case FUSE_OPEN:"
handled Publishing at viewfs/session.c "case FUSE_RENAME2:"
skipped LeftBehind "Only the application or an operator may remove an abandoned Git lockfile."
```

Capture checks two queued requests and one outstanding write each from the host, file API, Kata and Firecracker. Stopping new writes still allows pending ones to finish or fail. Both stores wait for the last one. XFS can stop between copying a file and Git. Btrfs captures both values in one step. A reply can be lost after publication. Even on interruption, the saved tree must be complete. Queue progress and eventual thaw assume weak fairness for starting and advancing a capture, timing out or running recovery. The daemon freezes registered cgroups. The application must drain other writers before asking for a checkpoint (D10).

```flow
model Capture
handled Idle at src/store.zig "pub fn checkpoint"
handled Draining at src/freezer.zig "pub fn begin"
handled Copying at src/store.zig "pub fn takeSnapshots"
handled Partial at src/xfs.zig "fn cloneTree"
handled Sealed at src/store.zig "pub fn finishCheckpoint"
handled Durable at src/store.zig "pub fn sync"
handled Recovering at src/freezer.zig "pub fn recover"
```

Integrate explores a parent, child and common base with three possible contents for a file that has no automatic merge rule. Git may be busy. A conflict leaves the child’s version for resolution. The model tracks published versions, including an interruption after the parent is durable and before the child advances. Recovery rolls back the unfinished view. Tests exercise real file formats, Git and partial writes.

```flow
model Integrate
handled Clean at src/rebase.zig "pub fn merge"
handled GitBusy at src/rebase.zig "error.GitBusy"
handled Unresolved at src/conflicts.zig "pub fn resolve"
handled Rebasing at src/rebase.zig "pub fn rebase"
handled Merging at src/rebase.zig "fn mergeInto"
handled ParentSaved at src/edit.zig "pub fn finish"
handled Repair at src/store.zig "pub fn mend"
```

FileAPI checks socket-only and dual-listener service modes, two clients with independently cached revisions, two paths and up to three fresh versions. Dropped replies and service restarts allow stale retries. Create includes mkdir, write includes replace and edit. The model assumes the transport has authenticated the client, fresh replacement tokens and a single service lock. Direct editors, file contents, TLS itself and power loss fall outside this model.

```flow
model FileAPI
handled Ready at fileapi/http.go "func (v *view) handler"
handled Forbidden at fileapi/server.go "tls.RequireAndVerifyClientCert"
handled Conflict at fileapi/files.go "func (t *target) expected"
handled Preparing at fileapi/http.go "v.mu.Lock()"
handled Published at fileapi/files.go "errPublished"
handled Offline at fileapi/agentfs-files@.service "Restart=on-failure"
```

Replica checks the proposed D21 protocol independently of the local implementation. Two hosts can take three successive ownership generations and save three versions. Each transfer needs both project and Git objects before manifest verification. Transfers can finish out of order. The model assumes effective fencing, immutable objects, an atomic conditional pointer update and eventual reassignment. Failover can lose unpublished local saves. It omits deletion and the replication service remains unimplemented.

```flow
model Replica
skipped Current "D21 proposes tracking the latest recoverable manifest."
skipped Pending "D21 proposes asynchronous uploads with generation checks."
skipped Fenced "D21 requires an external coordinator to revoke access before reassignment."
```

Rounds counts interchangeable agents at the barriers in the [project workload](bench-comparison.md#workloads). Eight or sixteen agents edit, check Git status, build, test and commit. The first saved view must include one new commit for an independent view or all new commits for a shared view. Checkpoint replies and change-log drains can interleave. A shared round can issue one request for the whole group or one per writer. Verification and cleanup must finish before measurements enter the report. The model checks one round with up to sixteen outstanding requests. It assumes each phase can advance or fail.

```flow
model Rounds
handled Editing at bench/src/agentfs_bench/compare_workloads.py "def edit"
handled Status at bench/src/agentfs_bench/compare_workloads.py "def status"
handled Building at bench/src/agentfs_bench/compare_workloads.py "def build"
handled Testing at bench/src/agentfs_bench/compare_workloads.py "target/t{a}"
handled Committing at bench/src/agentfs_bench/compare_workloads.py "def commit"
handled Saving at bench/src/agentfs_bench/compare_workloads.py "def checkpoint_burst"
handled Checking at bench/src/agentfs_bench/compare_workloads.py "restored = made.restore"
handled Verified at bench/src/agentfs_bench/compare.py "def verified_batch"
handled Recorded at bench/src/agentfs_bench/compare.py "raw.write"
handled Aborted at bench/src/agentfs_bench/compare.py "yield batch"
```
