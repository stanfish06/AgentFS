# Architecture

How the parts of AgentFS fit together. The reasons behind each choice are records in `docs/design.md`; this file says what exists and how it connects.

Built so far: the kernel layer in `src/` and the benchmark in `bench/`. Everything about the daemon is a plan.

## Scope

AgentFS is a file system layer for the sandboxes that AI agents work in. An application asks it for a view of a workspace for each sandbox. Agents branch, checkpoint, look back and merge through tools of that application. A workspace can hold any kind of file: tables, sheets, reports, images, code, installed packages and build output. It can live for weeks.

Not covered: process memory (D2), network effects, and isolation of the sandbox itself. Two other projects are called AgentFS, one by Turso and the system of arXiv 2612.33321. This project is neither.

| Term | Meaning |
| --- | --- |
| Workspace | A named line of work with its own rights, a main view and any number of branches |
| View | The folder one or more sandboxes work in |
| Branch | A view that starts from the state of another view |
| Checkpoint | A read-only copy of a view at one moment |
| Build folder | Output that a build can recreate, such as `node_modules` or `target` |

## Deployment

One Linux server, possibly without internet, runs the application, the daemon and 8 to 16 agents at once. The kernel is stock, 6.12 or newer. Sandboxes are containers first and Kata microVMs later.

```mermaid
flowchart LR
    app["application"] -->|"requests on a Unix socket"| daemon["AgentFS daemon, root"]
    daemon -->|"events: conflict, quota, checkpoint"| app
    daemon -->|"snapshots, mounts"| store[("btrfs volume")]
    store -->|"view as work folder"| a["sandbox of agent A"]
    store -->|"view as work folder"| b["sandbox of agent B"]
```

Sandboxes get a mounted folder and no other access to the store or the daemon.

## Modules

| Module | Stack | Owns |
| --- | --- | --- |
| `src/` | Zig | System calls for btrfs subvolumes and mounts; later the daemon |
| `bench/` | Python and Zig | The comparison of mechanisms and the checks behind D8 to D10 |

## Contracts

| Boundary | Defined in |
| --- | --- |
| `bench-driver` command line, used by the Python code | `bench/driver.zig` |
| Benchmark options | `bench/src/agentfs_bench/config.py` |

The daemon's requests are planned as JSON lines: create a workspace, grant, open a view, branch, checkpoint, list states, diff, restore, merge, discard, put aside, subscribe.

## Storage

Everything is on one btrfs volume (D1). A view is a writable snapshot (D8), and each of its build folders is a nested subvolume (D9).

```mermaid
flowchart TB
    base["workspace start, read-only"] -->|"snapshot"| lead["view of the lead, writable"]
    lead -->|"snapshot"| ck["checkpoint, read-only"]
    lead -->|"snapshot"| child["view of a child, writable"]
    lead --- tl["target/, own subvolume"]
    child --- tc["target/, own subvolume"]
    tl -->|"snapshot"| tc
```

- Checkpoints: every step for the last hours, fewer with age.
- Build folders: kept while a branch is in use, dropped when it goes idle.
- All other files: stay recoverable (D5). Idle ones are packed (D14).
- Compression: Zstandard level 1 as files are written, a higher level for idle files.
- Quota: one simple quota per view. btrfs has them since kernel 6.7.

Compile caches (sccache, ccache) and package stores (pnpm, uv, cargo) are one folder per workspace, mounted writable into its sandboxes, so agents use each other's results live. Views link to the package store instead of holding packages, which also keeps one copy in memory (D15). Every view is mounted at the same path in its sandbox, because build tools store absolute paths. An agent can put a wrong result into a shared cache, so a cache never crosses workspaces.

## Flows

### Checkpoint

```mermaid
sequenceDiagram
    application->>daemon: checkpoint view
    daemon->>sandboxes: freeze
    daemon->>btrfs: read-only snapshot
    daemon->>sandboxes: thaw
    daemon->>application: checkpoint name
```

A step that changed nothing makes no checkpoint. The pause is explained in D10.

### Merge

```mermaid
sequenceDiagram
    application->>daemon: merge child into parent
    daemon->>btrfs: list changes of both since the branch
    daemon->>child: merge the parent's changes, one step per path
    alt a step reports a conflict
        daemon->>application: conflict with the three versions
    else merged
        application->>child: build and test
        daemon->>parent: freeze, checkpoint, write paths, thaw
        daemon->>application: merged
    end
```

A path changed on one side only is taken from that side. D11 to D13 explain the order, `.git` folders and the merge steps.

## Security and permissions

Rights are per workspace (D3). The daemon checks them when it opens a view: without read there is no view, and with read only the view is a read-only mount. It records the person, agent and step of every commit and merge.

The daemon runs as root, because mounting and `btrfs send` need it. It treats every path inside a workspace as hostile: a sandbox can place symbolic links anywhere.

## Observability

Planned events: merge finished, merge conflict, checkpoint, quota near and reached, folder put aside and brought back, access refused. Planned numbers: time of each checkpoint and freeze, disk used per view, checkpoints kept.

## Failure handling

- An operation of several steps undoes the finished ones when a later one fails.
- A merge that fails while writing to the parent goes back to the checkpoint taken before it.
- A sandbox must not stay frozen when the daemon dies. How is open.
- btrfs shares one volume between all agents, so a full volume stops all of them. Quotas limit each view.

## Performance

The main measure is file speed while many agents read and write. `make bench` compares the candidates; `docs/testing.md` (Benchmark) says how.

| Measure | Proposed limit |
| --- | --- |
| Build in a view, against a plain folder | At most 10% slower |
| Branch of a workspace with 100,000 files | Under 1 s |
| Checkpoint | Under 100 ms |

With 8 agents in a VM, builds on snapshots took as long as on a plain copy, the median checkpoint took 2 ms after a build and 16 ms while other agents rewrote tables, and after 1,000 checkpoints of one view a checkpoint took 2.4 ms instead of 1.9 ms. Two weak spots showed up: memory for files that every agent reads (D8, D15), and writes by several agents into one view (D6).

Known risk: agents that force writes to disk queue on the volume's commit. arXiv 2612.33321 measured 1.6 s for the slowest 1% with 64 sandboxes on btrfs. With 8 agents we measured 11 ms.

## Open questions

1. How do sandboxes keep one agent from clearing or editing the package store that all of them use (D15)?
2. How do put-aside files come back: unpacked by the daemon when asked, or on first access through fanotify pre-content events (kernel 6.14)?
3. How does btrfs behave with 10,000 checkpoints on one volume?
4. Do agents see earlier states as a read-only folder or only through tools?
5. Do views and file locks work the same in Kata microVMs over virtio-fs?
6. What do agents do to files in real runs? Nobody has published such recordings (arXiv 2612.31379).
7. Which license?
