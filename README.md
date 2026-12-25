# AgentFS

AgentFS gives each AI agent its own copy of a shared workspace, which it can branch, checkpoint, restore and merge back. The copies are btrfs snapshots, so unchanged files take no extra disk space.

It is at an early stage. The calls that create snapshots and mounts work, and so does a benchmark that compares ways to build this. The daemon that agents will talk to is not written yet, so there is nothing to install.

AgentFS is for Linux. It is not related to [Turso's AgentFS](https://github.com/tursodatabase/agentfs) or to the paper of the same name ([arXiv 2612.33321](https://arxiv.org/abs/2612.33321)).

---

### How it works

```mermaid
flowchart LR
    workspace["shared workspace"] -->|"snapshot"| a["agent A's copy"]
    workspace -->|"snapshot"| b["agent B's copy"]
    a -->|"snapshot"| c["checkpoint to go back to"]
    a -.->|"merge, planned"| workspace
    b -.->|"merge, planned"| workspace
```

A checkpoint of a web app with 17,000 files took 2 ms. Copying the folder file by file took 670 ms, even with shared disk blocks (Linux 6.18 VM, 8 CPUs).

- [Architecture](./docs/architecture.md): the parts, what is built and what is planned
- [Design decisions](./docs/design.md): each choice, its reasons and its measurements

### Development

- [Building and testing on Linux](./docs/development.md)
- [Testing standard and benchmark](./docs/testing.md)
