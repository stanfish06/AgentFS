# File API

An application can keep a connection to one workspace directory and work with files without starting a VM (D22). The host chooses the directory when it starts `agentfs-files`. The application never gets the management socket.

## Local service

Run `make build` inside `nix develop`. This example creates an ordinary directory owned by the current user. For checkpoints, follow the [managed view](#managed-view) example after installing the binary and service.

```bash
view="$HOME/.local/share/agentfs/views/demo"
mkdir -p "$view" "$HOME/.local/bin" "$HOME/.config/systemd/user"
install -m 755 zig-out/bin/agentfs-files "$HOME/.local/bin/"
install -m 644 fileapi/agentfs-files@.service "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now agentfs-files@demo.service
```

The unit starts with the user manager and restarts after a failed process. Its only listener is a mode 0600 socket in a mode 0700 runtime directory. Its lifetime follows the user manager. Stop it with `systemctl --user disable --now agentfs-files@demo.service`.

```bash
export AGENTFS_FILES_SOCKET="$XDG_RUNTIME_DIR/agentfs-files-demo/files.sock"
files="$HOME/.local/bin/agentfs-files"
printf 'one' | "$files" create notes
rev=$("$files" stat notes | python3 -c 'import json,sys; print(json.load(sys.stdin)["revision"])')
printf 'two' | "$files" edit notes --revision "$rev" --offset 0 --delete 3
"$files" read notes
curl --unix-socket "$AGENTFS_FILES_SOCKET" 'http://localhost/v1/list?path=.'
```

The `localhost` in the URL fills the HTTP host field. All bytes travel over the Unix socket. A local agent can reuse one HTTP/1.1 connection across calls. Reconnect after a restart and inspect the current revision before retrying a write.

To run in the foreground, use `zig-out/bin/agentfs-files serve --root "$view" --socket "$socket"`. Both paths must be absolute. Create the parent of `$socket` outside the view with mode 0700. Run as the unprivileged view owner. A second service cannot lock the same directory.

## Managed view

After [creating the demo workspace](development.md#try-the-daemon), use a separate instance for its main view. Run these commands in the shell with `$volume` and `AGENTFS_SOCKET` set. Keep the store private. The application only needs the file socket.

```bash
unit=agentfs-files@managed.service
drop="$HOME/.config/systemd/user/$unit.d"
view="$HOME/.local/share/agentfs/views/managed"
mkdir -p "$drop" "$view"
install -m 644 fileapi/managed.conf "$drop/"
systemctl --user daemon-reload
sudo mount --bind "$volume/mnt/store/workspaces/demo/views/main" "$view"
systemctl --user start "$unit"
export AGENTFS_FILES_SOCKET="$XDG_RUNTIME_DIR/agentfs-files-managed/files.sock"
printf 'one' | "$HOME/.local/bin/agentfs-files" create note
```

The [mount condition](https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html#ConditionPathIsMountPoint=) skips startup when the bind mount is missing. Start the unit once the correct view is mounted. Stop it before unmounting or changing views. Once every other writer has stopped, the host can save the project.

```bash
systemctl --user stop "$unit"
sudo umount "$view"
agentfs checkpoint demo main "file service edit"
```

## Requests

Use a relative `path` query parameter, URL-encoded. The path `.` selects the root for `list` and `stat`. The API rejects parent traversal, symlink traversal and crossing into a different mount. Use regular files and directories.

| Method | Path | Request and result |
| --- | --- | --- |
| GET | `/v1/list` | `offset` and `limit` select a page of directory entries. Default 100, maximum 1,000. Continue from `next` while present. |
| GET | `/v1/stat` | Get the kind, size, mode, modification time and opaque revision. |
| GET | `/v1/read` | Get up to 4 MiB of bytes from `offset`, optionally bounded by `limit`. `X-File-Size` gives the full size. |
| POST | `/v1/create`, `/v1/mkdir` | Create a new entry, optionally with an octal `mode`. Send file bytes for create. Existing name returns 409, or 412 with `If-None-Match: *`. |
| POST | `/v1/replace` | Replace the file with the body. |
| POST | `/v1/edit` | At byte `offset` remove `delete` bytes and insert the body. |
| POST | `/v1/rename` | Move to `to`. The destination must be absent. |
| POST | `/v1/remove` | Delete a file or an empty directory. |

Send the quoted `ETag` from a read or stat as `If-Match` on replace, edit, rename and remove. Missing preconditions return 428. A stale revision returns 412. Reread before retrying. Use the same header across list or read pages. The CLI accepts the unquoted `revision` field and pages reads automatically unless given `--limit`.

Writes accept at most 4 MiB. The resulting file after a splice must also fit. The server serializes its writers, syncs a temporary file and renames it over the old one. It preserves permission bits. The new inode has no other hard links or inherited copy of the old file’s extended attributes. A direct editor can still race the final revision check. Coordinate those writers through the application. An `applied_verify_state` response means the operation was published before confirmation failed.

## Remote clients

Only add TCP when an application needs remote access. Stop the socket-only process first. Start one process with the required private socket and all four network options. Both listeners see the same revisions and use the same writer lock. Use a dedicated client CA for this view. Every accepted client certificate gets the same file access. Keep keys and the socket outside the view.

```bash
zig-out/bin/agentfs-files serve --root "$view" --socket "$socket" \
  --listen "$address:8443" --cert "$server_cert" --key "$server_key" --client-ca "$client_ca"
```

The server requires mutual TLS 1.3. The client checks the server hostname. In another shell, set the corresponding certificate paths and use the hostname in the server certificate.

```bash
zig-out/bin/agentfs-files --url "https://$hostname:8443" \
  --ca "$server_ca" --cert "$client_cert" --key "$client_key" list .
```

The listeners each admit 64 connections and share 16 active request slots. The API returns 503 when the slots are busy. Apply bounded retries to reads. A write with an uncertain outcome needs a fresh read.

## Verification

`make checks-api` exercises Unix keep-alive, competing writes over both transports, TLS client authentication and the race detector. `make checks-api-vm` kills and restarts the installed user service, checks a stale retry, then saves and restores a managed edit on both filesystems.

`make bench-api` measures stat, read, create and edit over persistent local connections at 1, 8 and 16 clients. Use `make bench-api-vm` to run the same service and clients on Btrfs and XFS inside one disposable VM. Set `SAMPLES` and `BYTES` to change requests per client and file size. The paired reports under `bench/results/fileapi-pair-*/` retain every latency. Both commands verify the payloads outside the timed calls.

## Local request latency

A local application can reuse one connection per worker. At 16 clients, 95% of the 4 KiB reads finished within 0.6 ms on both VM disks. A one-byte conditional edit took 67.1 ms at p95 on Btrfs and 23.5 ms on XFS. Even clients writing separate files queue for one view’s writer lock. The edit rewrites the file, syncs it, renames it and syncs the parent directory.

These are p50 / p95 times for `aa6cd5b` with Go 1.27.4. Each client opened one Unix connection, warmed it with stat and sent 100 requests per operation. Reads and creates use 4 KiB. Edits replace the first byte of a 4 KiB file using the previous response’s revision. Timing includes sending the request and receiving the whole response. It excludes service startup, checking the payload and starting a VM.

The ext4 rows ran directly on the Ryzen 7 8845HS host with Linux 6.18.52. Compare Btrfs and XFS within their paired run on the [same VM configuration](bench-comparison.md#project-measurements). The service and its clients ran together inside that VM. These measurements cover only the local socket.

| Store | Clients | Stat, µs | Read, µs | Create, ms | Edit, ms |
| --- | --- | --- | --- | --- | --- |
| Host ext4 | 1 | 61.2 / 103.7 | 50.2 / 83.6 | 1.199 / 1.304 | 1.305 / 1.449 |
| Host ext4 | 8 | 68.0 / 148.6 | 74.5 / 232.3 | 8.724 / 9.329 | 9.050 / 9.538 |
| Host ext4 | 16 | 96.1 / 342.2 | 214.4 / 525.3 | 17.168 / 17.967 | 18.227 / 19.059 |
| VM Btrfs | 1 | 66.8 / 134.5 | 86.5 / 116.7 | 3.407 / 4.108 | 4.366 / 4.999 |
| VM Btrfs | 8 | 99.3 / 233.8 | 118.7 / 297.4 | 30.767 / 32.290 | 33.328 / 37.370 |
| VM Btrfs | 16 | 81.3 / 360.8 | 149.0 / 561.6 | 63.119 / 69.110 | 41.495 / 67.096 |
| VM XFS | 1 | 68.7 / 122.7 | 84.6 / 115.8 | 1.870 / 2.490 | 1.555 / 2.145 |
| VM XFS | 8 | 109.7 / 237.6 | 122.8 / 333.7 | 20.178 / 21.498 | 11.115 / 12.098 |
| VM XFS | 16 | 104.9 / 323.7 | 171.1 / 553.8 | 41.687 / 44.106 | 21.901 / 23.503 |
