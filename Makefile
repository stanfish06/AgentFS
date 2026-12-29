# Task entry point. `make help` lists targets. Run inside `nix develop`.
SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

export STORE_FS ?= btrfs
export VOLUME_DIR ?= $(CURDIR)/.volume$(if $(filter xfs,$(STORE_FS)),/xfs)
export AGENTFS_VOLUME ?= $(VOLUME_DIR)/mnt
# Mounts need root or a user namespace of their own
NAMESPACE := unshare --mount $(if $(filter 0,$(shell id -u)),,--user --map-root-user)
PYTHON := $(CURDIR)/bench/.venv/bin/python

.PHONY: help setup build docs models fmt lint test check volume volume-down volume-status volume-remove \
	daemon fetch checks checks-vm checks-xfs-vm checks-viewfs storage-vm bench bench-quick bench-vm compare-vm \
	guest-preflight checks-api checks-api-vm bench-api bench-api-vm checks-guests compare-guests compare-builds

help: ## List targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-z-]+:.*## / {printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

setup: ## Install the Python environment and the git hooks
	cd bench && uv sync
	lefthook install

build: ## Build the daemon, benchmark driver, FUSE helper and application API
	zig build -Doptimize=ReleaseSafe
	$(MAKE) -C viewfs
	$(MAKE) -C fileapi

docs: ## Check doc structure, links and decision references
	agentdoc check --walk

models: ## Check every TLA+ model and its code links, fail on unchecked pairs
	@agentdoc check --json | python3 -c 'import json, pathlib, sys; \
	  r = json.load(sys.stdin); print(json.dumps(r, indent=2)); \
	  paths = pathlib.Path("docs/models"); \
	  pairs = {str(p) for p in paths.glob("*.tla")}; \
	  passed = {m["file"] for m in r.get("models", []) if m["status"] == "passed" and m["states"] > 0}; \
	  sys.exit(0 if pairs and pairs == passed == {str(p.with_suffix(".tla")) for p in paths.glob("*.cfg")} and not r["errors"] else 1)'

fmt: ## Format every file
	zig fmt build.zig src bench/*.zig
	$(MAKE) -C viewfs fmt
	$(MAKE) -C fileapi fmt
	cd bench && uv run ruff format . && uv run ruff check --fix .
	shfmt -i 2 -w scripts
	nixfmt flake.nix nix/*.nix

lint: ## Check format, lint and types
	zig fmt --check build.zig src bench/*.zig
	$(MAKE) -C viewfs lint
	$(MAKE) -C fileapi lint
	cd bench && uv run ruff format --check . && uv run ruff check . && uv run ty check --error-on-warning
	shfmt -i 2 -d scripts
	shellcheck scripts/*.sh
	nixfmt --check flake.nix nix/*.nix

test: build ## Run unit and wire protocol tests
	zig build test --summary all
	$(MAKE) -C viewfs test
	$(MAKE) -C fileapi test

check: docs lint test ## Docs, format, lint, types and unit tests

volume: ## Create and mount a development image (Btrfs by default, STORE_FS=xfs for XFS)
	scripts/volume.sh up

volume-down: ## Unmount the volume and keep its image
	scripts/volume.sh down

volume-status: ## Show the volume and the size of its image
	scripts/volume.sh status

volume-remove: ## Delete the volume image, after a prompt
	scripts/volume.sh remove

daemon: build ## Run the daemon on the mounted volume (STORE_FS=xfs for the XFS image)
	@mountpoint -q "$(AGENTFS_VOLUME)" || { echo "no volume at $(AGENTFS_VOLUME); run 'make volume STORE_FS=$(STORE_FS)'"; exit 1; }
	mkdir -p "$(VOLUME_DIR)" "$(AGENTFS_VOLUME)/store"
	sudo "$(CURDIR)/zig-out/bin/agentfs" serve --store "$(AGENTFS_VOLUME)/store" \
		--socket "$(VOLUME_DIR)/agentfs.sock" --owner $(shell id -u)

checks: build ## Run the correctness checks on the mounted volume
	@mountpoint -q $(AGENTFS_VOLUME) || { echo "no volume at $(AGENTFS_VOLUME); run 'make volume'"; exit 1; }
	cd bench && $(NAMESPACE) $(PYTHON) -m pytest $(ARGS)

checks-viewfs: ## Test the protocol and three local Linux FUSE mounts
	$(MAKE) -C viewfs check

checks-api: ## Test local sockets, authenticated HTTPS and concurrent edits with the race detector
	$(MAKE) -C fileapi check

checks-api-vm: build ## Restart the local systemd service inside the disposable test VM
	VM_USER=root scripts/vm.sh 'scripts/check-api-service.sh'

SAMPLES ?= 100
BYTES ?= 4096
bench-api: ## Measure persistent file requests with 1, 8 and 16 local clients
	$(MAKE) -C fileapi bench

bench-api-vm: ## Measure Unix socket file requests on both disposable VM disks
	@[[ "$(SAMPLES)" =~ ^[1-9][0-9]*$$ && "$(BYTES)" =~ ^[1-9][0-9]*$$ ]] || exit 2
	$(MAKE) -C fileapi bench-build
	scripts/vm.sh 'set -eu; mkdir -p bench/results; \
		out=$$(mktemp -d bench/results/fileapi-pair-XXXXXXXX); echo "Results in $$out"; \
		for disk in /store /xfs; do fs=$$(stat -f -c %T "$$disk"); echo "$$fs"; \
		zig-out/bin/agentfs-files-bench -binary zig-out/bin/agentfs-files \
			-results "$$disk" -samples $(SAMPLES) -bytes $(BYTES); \
		cp "$$disk"/fileapi-*/report.json "$$out/$$fs.json"; done'

guest-preflight: ## Verify nested KVM, guest devices, runtimes and images
	VM_PROFILE=vm-clients VM_USER=root scripts/vm.sh 'set -eu; \
		for dev in kvm fuse vhost-vsock; do test -c /dev/$$dev || { echo "missing /dev/$$dev"; exit 1; }; done; \
		test -s "$$AGENTFS_GUEST_CLOSURE"; test -s "$$KATA_ASSETS/vmlinux.container"; \
		test -s "$$KATA_CONFIG"; ctr --version; kata-runtime --version; "$$KATA_CLH" --version; firecracker --version; \
		kata-runtime check'

checks-vm: build ## Run the correctness checks in the test VM, as a user and as root
	scripts/vm.sh 'cd bench && unshare --user --map-root-user --mount .venv/bin/python -m pytest $(ARGS)'
	VM_USER=root scripts/vm.sh 'cd bench && unshare --mount .venv/bin/python -m pytest $(ARGS)'

checks-xfs-vm: build ## Run the daemon and XFS checks in the test VM
	VM_USER=root scripts/vm.sh 'cd bench && AGENTFS_VOLUME=/xfs unshare --mount \
		.venv/bin/python -m pytest --ignore=tests/test_candidates.py $(ARGS)'

storage-vm: ## Verify both VM disks and the Btrfs and XFS development images
	scripts/vm.sh 'set -eu; for fs in /store /xfs; do \
		findmnt -n -o TARGET,SOURCE,FSTYPE,OPTIONS "$$fs"; \
		echo old > "$$fs/original"; cp --reflink=always "$$fs/original" "$$fs/clone"; \
		echo new > "$$fs/clone"; test "$$(cat "$$fs/original")" = old; done; \
		scripts/check-images.sh'

fetch: ## Download the projects the build workload uses
	scripts/fetch.sh

# A cgroup of its own lets the memory workload count only its own page cache
RUN_BENCH = systemd-run --user --scope --quiet --property=MemoryAccounting=yes $(NAMESPACE) \
	$(PYTHON) -m agentfs_bench $(ARGS)

bench: build fetch ## Run the full benchmark on the mounted volume
	@mountpoint -q $(AGENTFS_VOLUME) || { echo "no volume at $(AGENTFS_VOLUME); run 'make volume'"; exit 1; }
	cd bench && $(RUN_BENCH) --config bench.toml

bench-quick: build fetch ## Run a small version of the benchmark on the mounted volume
	@mountpoint -q $(AGENTFS_VOLUME) || { echo "no volume at $(AGENTFS_VOLUME); run 'make volume'"; exit 1; }
	cd bench && $(RUN_BENCH) --config quick.toml

bench-vm: build fetch ## Run a small version of the benchmark in the test VM
	VM_TIMEOUT=60m scripts/vm.sh 'cd bench && PYTHONPATH=src unshare --user --map-root-user --mount \
		.venv/bin/python -m agentfs_bench --config $(or $(CONFIG),quick.toml)'

compare-vm: build ## Compare Btrfs and XFS (CONFIG=compare.toml for full, ARGS=--dm-thin for thin snapshots)
	VM_TIMEOUT=3h VM_USER=root scripts/vm.sh 'cd bench && PYTHONPATH=src unshare --mount --propagation private \
		.venv/bin/python -m agentfs_bench.compare --config $(or $(CONFIG),compare-quick.toml) $(ARGS)'

compare-builds: build fetch ## Compare warm Rust and web builds on both stores against private copies
	VM_TIMEOUT=2h VM_USER=root VM_PROFILE=vm-clients scripts/vm.sh 'cd bench && PYTHONPATH=src unshare --mount --propagation private \
		.venv/bin/python -m agentfs_bench.compare_builds $(ARGS)'

GUEST_FS ?= btrfs
KATA_VMM ?= qemu
compare-guests: build ## Compare native, virtio-fs and guest FUSE requests (GUEST_FS=xfs, SAMPLES=100)
checks-guests: build ## Share a view between Kata and Firecracker (GUEST_FS=btrfs|xfs, KATA_VMM=qemu|clh)
compare-guests checks-guests:
	@case "$(GUEST_FS)" in btrfs|xfs) ;; *) echo "GUEST_FS must be btrfs or xfs"; exit 2;; esac
	@case "$(KATA_VMM)" in qemu|clh) ;; *) echo "KATA_VMM must be qemu or clh"; exit 2;; esac
	@if [[ "$@" == compare-guests ]]; then \
		[[ "$(SAMPLES)" =~ ^([1-9][0-9]{0,2}|1000)$$ ]] || { echo "set SAMPLES to 1..1000"; exit 2; }; fi
	VM_PROFILE=vm-clients VM_USER=root VM_TIMEOUT=15m scripts/vm.sh 'set -eu; scripts/guest-image.sh; \
		cd bench && KATA_VMM=$(KATA_VMM) AGENTFS_VOLUME=$(if $(filter xfs,$(GUEST_FS)),/xfs,/store) \
		GUEST_SAMPLES=$(if $(filter compare-guests,$@),$(SAMPLES),0) .venv/bin/python -u guests.py'
