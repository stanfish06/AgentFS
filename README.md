# AgentFS

AgentFS gives an AI agent a branch of a Linux workspace, or lets several agents edit one live view. Checkpoints keep project files and Git state on Btrfs or reflink-enabled XFS.

- **Edit without a VM.** The [file service](./docs/fileapi-usage.md) uses a Unix socket locally and offers HTTPS with mutual TLS for remote clients.
- **Run builds in a sandbox.** The host, Kata with QEMU, and standalone Firecracker can mount the same view. Stop writers before checkpointing a shared VM workspace.
- **Bring branches together.** Merge [Git histories](./docs/repositories.md), text, and [structured data](./docs/data-files.md). Resolve conflicts in the branch before updating its parent.

---

### Development

[Build on Linux](./docs/development.md) | [Tests and benchmarks](./docs/testing.md) | [Architecture](./docs/architecture.md) | [Design decisions](./docs/design.md)

[MIT license](./LICENSE)
