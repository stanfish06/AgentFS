# Development

How to set up this repo on Linux and run what exists. `docs/testing.md` says what each check covers.

## Requirements

- Linux with [Nix](https://nixos.org/download/) and flakes enabled. The dev shell brings every other tool.
- KVM (`/dev/kvm`), for the test VM.
- sudo, only to mount a btrfs volume on your own machine.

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
```

`make check` takes seconds and covers docs, format, lint, types and unit tests. `make checks-vm` tests behaviour on real btrfs in a throwaway VM and needs no root.

## Try the daemon

```bash
make volume
make daemon
```

`make daemon` runs in the foreground, asks for your sudo password and stops with Ctrl-C. In a second terminal, inside `nix develop`:

```bash
export AGENTFS_SOCKET=$PWD/.volume/agentfs.sock
alias agentfs=$PWD/zig-out/bin/agentfs
agentfs create demo --uid $(id -u) --gid $(id -g) --build target
agentfs views demo
```

The answer names the folder of the view. Only root can enter the store, so mount that folder into a container, tell the daemon about the container, and take a checkpoint:

```bash
view=$PWD/.volume/mnt/store/workspaces/demo/views/main
docker run -d --name box -u $(id -u) -w /work -v $view:/work alpine sh -c 'while :; do date >> log; sleep 1; done'
agentfs attach demo main /sys/fs/cgroup$(cut -d: -f3 /proc/$(docker inspect -f '{{.State.Pid}}' box)/cgroup)
agentfs checkpoint demo main "first try" --by $USER
agentfs checkpoint demo main "a moment later"
agentfs log demo main
agentfs branch demo main fix
agentfs diff demo fix
agentfs restore demo main@1 old
sudo cat $PWD/.volume/mnt/store/workspaces/demo/views/old/log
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
echo done | sudo tee $PWD/.volume/mnt/store/workspaces/demo/views/fix/result
agentfs merge demo fix "add the result" --by $USER
docker exec box cat /work/result
```

## Run on your own machine

```bash
make volume
make checks
make bench
make volume-down
```

`make volume` creates a btrfs image file in `.volume/` and asks for your sudo password to mount it. The file grows with its content, up to 80 GB. `make volume-remove` deletes it.

`make bench` took 23 minutes in our test VM; `make bench-quick` is a small version. Both download the projects they build on first use, and write a report to `bench/results/`.
