# viewfs

Serve one AgentFS view to local tools and Linux guests. Read `docs/architecture.md` (Storage, Security and permissions) and records D5, D6 and D23 in `docs/design.md`.

Read `docs/viewfs-guests.md` (Endpoints, Shared access, Verification).

## Layout

- `viewfs/viewfs.c` binds Unix and vsock listeners and drops credentials for each connection.
- `viewfs/mount.c` relays Linux FUSE requests. `viewfs/session.c` handles files, inode references and locks.
- `viewfs/viewfs.h` sets limits. `viewfs/tests.py` exercises the protocol and real mounts.

## Rules

- Treat each guest as untrusted. Open paths relative to an approved view. Scope open handles and locks to their session (D3, D6).
- Preserve exclusive creates, atomic rename and read-after-reopen across host and VM clients (D6).
- Keep the management socket and raw store outside the export (D3).
