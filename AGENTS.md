# AgentFS

File system layer that gives each AI agent a branch of a shared workspace on Btrfs or reflink-enabled XFS. Read `docs/architecture.md` for system architecture, `docs/design.md` for design decisions, `docs/testing.md` for the testing standard and `docs/AGENTS.md` for the documentation standard.

## Modules

Read a module's `AGENTS.md` before editing in it.

- `src/`: Zig
- `bench/`: Python and Zig
- `viewfs/`: C and Linux FUSE
- `fileapi/`: Go

## Tasks

Run tasks through the `Makefile` from the repo root: `make help` lists the targets. Run `make check` before each commit.

Project skills are in `.agents/skills/`; prefer them over global skills.

## Commits and pull requests

Commits use Git's configured author and committer identities, with no `Co-authored-by:` trailers for AI agents or models. Pull request descriptions do not end with a `Generated with ...` line for AI agents or models.
