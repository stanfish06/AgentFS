# fileapi

Expose one live workspace view to an application without a guest. Read `docs/architecture.md` (Contracts, Security and permissions) and records D3 and D6 in `docs/design.md`.

## Layout

- The command starts a persistent service or sends file requests to a running service.

## Rules

- Keep one root per service and accept only relative paths within that root (D3).
- Give local clients a private Unix socket. Network access is opt-in with authenticated TLS (D3).
- Serialize competing conditional updates and reject a stale revision (D6).
