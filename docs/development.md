# Development

How to set up this repo on Linux and run what exists. `docs/testing.md` says what each check covers.

## Requirements

- Linux with [Nix](https://nixos.org/download/) and flakes enabled. The dev shell brings every other tool.
- KVM (`/dev/kvm`) for the test VM. The [Kata and Firecracker checks](viewfs-guests.md#verification) also need nested KVM. Local mounts use `/dev/fuse` and `fusermount3`.
- Host sudo for a development image or privileged workspace daemon. The [file service](fileapi-usage.md#local-service) runs as the directory owner without a VM.

## Set up

```bash
nix develop
make setup
```

`make setup` installs the Python environment and a pre-commit hook that formats and lints staged files. Run every command below inside `nix develop`. `make help` lists all targets.

## Check a change

```bash
make check
make checks-vm
make checks-xfs-vm
```

`make check` covers docs, TLA+ models, format, lint, types and unit tests. The two VM checks use real filesystems and need no host root. See [testing](testing.md) for the guest and API checks.

## Try the daemon

Choose one store for both terminals. Btrfs is the default. To use XFS set `export STORE_FS=xfs` in each shell. The XFS image, mountpoint and socket live under `.volume/xfs/`. The Btrfs ones stay in `.volume/`.

```bash
make volume
make daemon
```

`make daemon` runs in the foreground, asks for your sudo password and stops with Ctrl-C. In a second terminal, inside `nix develop`:

```bash
volume="$PWD/.volume"
if [ "${STORE_FS:-btrfs}" = xfs ]; then volume="$volume/xfs"; fi
export AGENTFS_SOCKET="$volume/agentfs.sock"
export PATH="$PWD/zig-out/bin:$PATH"
agentfs create demo --uid $(id -u) --gid $(id -g) --build target
agentfs views demo
```

The answer names the folder of the view. Only root can enter the store, so mount that folder into a container, tell the daemon about the container, and take a checkpoint:

```bash
view=$volume/mnt/store/workspaces/demo/views/main
docker run -d --name box -u $(id -u) -w /work -v $view:/work alpine sh -c 'while :; do date >> log; sleep 1; done'
agentfs attach demo main /sys/fs/cgroup$(cut -d: -f3 /proc/$(docker inspect -f '{{.State.Pid}}' box)/cgroup)
agentfs checkpoint demo main "first try" --by $USER
agentfs checkpoint demo main "a moment later"
agentfs log demo main
agentfs branch demo main fix
agentfs diff demo fix
agentfs restore demo main@1 old
sudo cat $volume/mnt/store/workspaces/demo/views/old/log
```

The container goes on writing in `main`. Save that and take it into the branch:

```bash
agentfs checkpoint demo main "more lines"
agentfs rebase demo fix --by $USER
agentfs log demo fix
```

When both sides changed a text in different lines, git merges it and the answer lists it under `merged`. Other files that both changed are under `conflicts` with a folder that holds the three versions. Edit the file in the view until it is right, then run `agentfs resolve demo fix`.

A rule names another program for some files. This one joins lists and sorts them:

```bash
agentfs rules demo '[{"path": "*.list", "run": ["sort", "-u", "-o", "%A", "%A", "%B"]}]'
```

`%A` is the version of the branch and gets the result, `%B` is that of the parent and `%O` the one both started from.

Change something in the branch and merge it. The container sees the new file:

```bash
echo done | sudo tee $volume/mnt/store/workspaces/demo/views/fix/result
agentfs merge demo fix "add the result" --by $USER
docker exec box cat /work/result
```

## Run the Btrfs build benchmark on the host

```bash
export STORE_FS=btrfs
make volume
make checks
make bench
make volume-down
```

These host benchmark commands use the Btrfs image. Both development images are sparse, up to 80 GiB by default. Stop the daemon and its mounts before `make volume-down`. For XFS use `make volume-down STORE_FS=xfs`. `make volume-remove` prompts before deleting the selected image. Use `make storage-vm` to exercise both image lifecycles entirely in a test VM.

`make bench` took 23 minutes in our test VM. `make bench-quick` runs a smaller version. Both download the projects they build on first use, and write a report to `bench/results/`.
