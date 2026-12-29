# fileapi

Expose one live workspace view to an application without a guest. Read `docs/architecture.md` (Contracts, Security and permissions) and records D3, D6 and D22 in `docs/design.md`.

Read `docs/fileapi-usage.md` (Local service, Requests, Remote clients).

## Layout

- `fileapi/main.go` runs the CLI. `fileapi/server.go` handles listeners, budgets and TLS.
- `fileapi/http.go` validates requests. `fileapi/files.go` reads and publishes files through the Linux calls in `fileapi/paths_linux.go`.
- `fileapi/http_test.go` and `fileapi/server_test.go` exercise the API and transports.
- `fileapi/agentfs-files@.service` starts a socket-only service. The optional `fileapi/managed.conf` requires a mounted view.

## Rules

- Keep one root per service and accept only relative paths within that root (D3).
- Give local clients a private Unix socket. Network access is opt-in with authenticated TLS (D3).
- Serialize competing conditional updates and reject a stale revision (D6).
