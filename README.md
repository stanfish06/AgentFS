# AgentFS

AgentFS gives each AI agent its own copy of a shared workspace, which it can branch, checkpoint, restore and merge back. The copies are btrfs snapshots, so unchanged files take no extra disk space.

It is at an early stage. The daemon can create workspaces, branch, checkpoint, restore and merge them. When two copies changed different lines of a text, or both have new commits, git merges them. JSON, TOML and YAML are merged by their keys, and CSV by its rows and columns. For other files that both changed, you name a program or somebody has to decide. There is no release to install.

---

### How it works

```mermaid
flowchart LR
    workspace["shared workspace"] -->|"snapshot"| a["agent A's copy"]
    workspace -->|"snapshot"| b["agent B's copy"]
    a -->|"snapshot"| c["checkpoint to go back to"]
    a -->|"merge"| workspace
    b -->|"merge"| workspace
```

A checkpoint of a web app with 17,000 files took 2 ms. Copying the folder file by file took 670 ms, even with shared disk blocks (Linux 6.18 VM, 8 CPUs).

- [Architecture](./docs/architecture.md): the parts, what is built and what is planned
- [Git repositories](./docs/repositories.md): what happens to commits, branches and staged files
- [Data files](./docs/data-files.md): how two versions of a JSON, TOML, YAML or CSV file become one
- [Design decisions](./docs/design.md): each choice, its reasons and its measurements

### Development

- [Building and testing on Linux](./docs/development.md)
- [Testing standard and benchmark](./docs/testing.md)

### License

[MIT](./LICENSE)
