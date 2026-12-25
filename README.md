# AgentFS

A file system layer for the sandboxes that AI agents work in. Each agent gets a view of a shared workspace that it can branch, checkpoint, compare, restore and merge. Views and checkpoints are btrfs snapshots.

Early stage: the kernel layer and a benchmark of the possible mechanisms exist. The daemon does not.

## Development

Needs Linux and Nix with flakes. The checks in the VM also need KVM.

```bash
nix develop        # shell with every tool
make setup         # Python environment and git hooks
make check         # docs, format, lint, types, unit tests
make checks-vm     # behaviour on real btrfs in a throwaway VM, no root
```

To run the benchmark on this machine:

```bash
make volume        # btrfs image file in .volume/, asks for your sudo password
make bench         # results go to bench/results/
make volume-down
```

`make help` lists every target.

## Documentation

- [Architecture](docs/architecture.md)
- [Design decisions](docs/design.md)
- [Testing](docs/testing.md)
