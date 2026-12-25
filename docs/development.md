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

## Run on your own machine

```bash
make volume
make checks
make bench
make volume-down
```

`make volume` creates a btrfs image file in `.volume/` and asks for your sudo password to mount it. The file grows with its content, up to 80 GB. `make volume-remove` deletes it.

`make bench` took 23 minutes in our test VM; `make bench-quick` is a small version. Both download the projects they build on first use, and write a report to `bench/results/`.
