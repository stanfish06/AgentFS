"""Launch Kata and Firecracker inside the disposable vm-clients machine."""

import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import time
import tomllib
from collections.abc import Callable
from contextlib import ExitStack
from pathlib import Path

from guest import PORT, UID, assert_locked, exclusive, publish
from tests.daemon import Daemon

BIN = Path("/repo/zig-out/bin")
JOB = Path("/job")
RUN = Path("/run/agentfs-guests")
DISK = Path("/xfs")
HOST = RUN / "host"
FILES = RUN / "user/files.sock"
CONTAINERD = RUN / "containerd.sock"
HYBRID = RUN / "fc.sock"
KATA_VMM = os.environ.get("KATA_VMM", "qemu")


class Guests(ExitStack):
    def __init__(self) -> None:
        super().__init__()
        self.children: dict[str, subprocess.Popen[bytes]] = {}
        self.virtiofsd = ""

    def spawn(self, name: str, *command: Path | str) -> subprocess.Popen[bytes]:
        print(f"starting {name}")
        with (JOB / f"{name}.log").open("ab") as log:
            process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        self.children[name] = process
        self.callback(self.stop, name)
        return process

    def stop(self, name: str) -> None:
        child = self.children.pop(name, None)
        if child is None or child.poll() is not None:
            return
        child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait(timeout=5)

    def wait(self, description: str, condition: Callable[[], object], timeout: int = 90) -> None:
        print(f"waiting for {description}")
        end = time.monotonic() + timeout
        while not condition():
            for name, child in self.children.items():
                if child.poll() is not None:
                    raise RuntimeError(f"{name} exited {child.returncode} before {description}")
            if time.monotonic() > end:
                raise TimeoutError(description)
            time.sleep(0.05)

    def kata(self, baseline: Path) -> str:
        if KATA_VMM not in ("qemu", "clh"):
            raise ValueError("expected qemu or clh")
        config = RUN / "configuration.toml"
        source = Path(os.environ["KATA_CONFIG"]).with_name(f"configuration-{KATA_VMM}.toml")
        text = source.read_text()
        text, count = re.subn(r"(?m)^virtio_fs_cache\s*=.*$", 'virtio_fs_cache = "never"', text)
        if count != 1:
            raise RuntimeError("expected one Kata virtio_fs_cache setting")
        hypervisor = tomllib.loads(text)["hypervisor"][KATA_VMM]
        virtiofsd = hypervisor["virtio_fs_daemon"]
        if KATA_VMM == "clh":
            # The packaged configuration names a sibling of kata-runtime.
            # Nix packages Cloud Hypervisor separately. Update the allowed path too.
            text = text.replace(hypervisor["path"], os.environ["KATA_CLH"])
        config.write_text(text)
        os.environ["KATA_CONF_FILE"] = str(config)
        self.spawn(
            "containerd",
            "containerd",
            "--address",
            CONTAINERD,
            "--root",
            DISK / "containerd",
            "--state",
            RUN / "state",
        )
        self.wait("containerd", CONTAINERD.is_socket)
        self.spawn(
            "kata",
            "ctr",
            "--address",
            CONTAINERD,
            "run",
            "--rm",
            "--runtime",
            "io.containerd.kata.v2",
            "--net-host",
            "--rootfs",
            "--cap-add",
            "CAP_SYS_ADMIN",
            "--cap-add",
            "CAP_MKNOD",
            "--mount",
            f"type=bind,src={baseline},dst=/baseline,options=rbind:rw",
            DISK / "guest-root",
            "agentfs-kata",
            "/init",
            "kata",
        )
        # This test machine contains exactly one Kata sandbox. QEMU uses a kernel CID.
        # Cloud Hypervisor listens on Kata's clh.sock and connects out via its port suffix.
        endpoints: set[str] = set()

        def discover() -> bool:
            if KATA_VMM == "clh":
                for line in Path("/proc/net/unix").read_text().splitlines():
                    if line.endswith("/clh.sock"):
                        base = Path(line.split()[-1])
                        if base.is_socket():
                            endpoints.add(f"unix:{base}_{PORT}")
            for path in Path("/proc").glob("[0-9]*/cmdline"):
                try:
                    args = path.read_bytes()
                except (FileNotFoundError, ProcessLookupError):
                    continue
                binary = args.split(b"\0", 1)[0]
                if KATA_VMM == "qemu" and b"qemu-system" in binary:
                    for cid in re.findall(rb"guest-cid=(\d+)", args):
                        endpoints.add(f"vsock:{int(cid)}:{PORT}")
                if binary == os.fsencode(virtiofsd) and not self.virtiofsd:
                    # Check the running server. Editing a config does not ensure Kata used it.
                    caches = re.findall(rb"[\0,](?:--)?cache[=\0]([^\0,]+)", args)
                    if caches != [b"never"]:
                        raise RuntimeError(f"unexpected virtiofsd cache policy: {caches!r}")
                    self.virtiofsd = subprocess.check_output(
                        [virtiofsd, "--version"], text=True, timeout=5
                    ).strip()
            return bool(endpoints and self.virtiofsd)

        self.wait(f"Kata {KATA_VMM} endpoint and virtiofsd", discover)
        (endpoint,) = endpoints
        print(f"Kata {KATA_VMM} {endpoint}, {self.virtiofsd}, cache=never")
        return endpoint

    def firecracker(self) -> None:
        config = RUN / "fc.json"
        args = "console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda ro init=/init"
        config.write_text(
            json.dumps(
                {
                    "boot-source": {
                        "kernel_image_path": os.environ["KATA_ASSETS"] + "/vmlinux.container",
                        "boot_args": args,
                    },
                    "machine-config": {"vcpu_count": 2, "mem_size_mib": 1024},
                    "drives": [
                        {
                            "drive_id": "root",
                            "path_on_host": str(DISK / "guest.ext4"),
                            "is_root_device": True,
                            "is_read_only": True,
                        }
                    ],
                    "vsock": {"guest_cid": 42, "uds_path": str(HYBRID)},
                }
            )
        )
        self.spawn("firecracker", "firecracker", "--no-api", "--config-file", config)

    def api(self, view: Path) -> None:
        # The application process can reach just the selected directory.
        folder = RUN / "app"
        folder.mkdir()
        subprocess.run(["mount", "--bind", view, folder], check=True)
        self.callback(subprocess.run, ["umount", folder], check=True)
        self.spawn(
            "api",
            "runuser",
            "-u",
            "dev",
            "--",
            BIN / "agentfs-files",
            "serve",
            "--root",
            folder,
            "--socket",
            FILES,
        )
        self.wait("application socket", FILES.is_socket)

    def mount(self, view: Path, kata_endpoint: str) -> None:
        endpoint = RUN / "view.sock"
        self.spawn(
            "broker",
            BIN / "viewfs",
            "serve",
            view,
            f"unix:{endpoint}",
            f"unix:{HYBRID}_{PORT}",
            kata_endpoint,
        )
        self.wait("file broker", endpoint.is_socket)
        self.spawn("host", BIN / "viewfs", "mount", HOST, f"unix:{endpoint}")
        self.wait("host mount", HOST.is_mount)


def files(*args: str, data: bytes | None = None) -> bytes:
    return subprocess.run(
        [BIN / "agentfs-files", "--socket", FILES, *args],
        input=data,
        capture_output=True,
        check=True,
        timeout=10,
    ).stdout


def try_lock() -> bool:
    with (HOST / "guard").open("r+b") as guard:
        try:
            fcntl.lockf(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            return False


def project(clients: Guests) -> None:
    names = ("kata", "firecracker", "host")
    for name in names[:2]:
        clients.wait(f"{name} mount", (HOST / f"{name}.ready").exists)
    first = files("read", "firecracker.ready")
    assert first and first != files("read", "kata.ready")
    with (HOST / "guard").open("r+b") as guard:
        fcntl.lockf(guard, fcntl.LOCK_EX)
        fcntl.flock(guard, fcntl.LOCK_EX)
        publish(HOST / "source.py", b"print(1)\n")
        (HOST / "begin").touch()
        exclusive(HOST, "host")
        for name in names[:2]:
            clients.wait(f"{name} lock check", (HOST / f"{name}.result").exists)
    winners = [name for name in names if (HOST / f"{name}.result").read_text() == "won"]
    assert winners == [(HOST / "winner").read_text()]
    print("Old descriptor, reopen, exclusive create and both host locks passed")

    # Pass an API edit to both guests. Keep its revision for a late retry.
    base = json.loads(files("stat", "source.py"))["revision"]
    edited = files(
        "edit", "source.py", "--revision", base, "--offset", "6", "--delete", "1", data=b"2"
    )
    revision = json.loads(edited)["revision"]
    assert revision != base and (HOST / "source.py").read_bytes() == b"print(2)\n"
    (HOST / "project").touch()
    clients.wait("Git index owner", (HOST / "index-held").exists)
    lock = HOST / ".git/index.lock"
    try:
        lock.touch(exist_ok=False)
    except FileExistsError:
        pass
    else:
        raise AssertionError("host acquired Kata's Git index lock")
    (HOST / "host-busy").touch()
    clients.wait("cross-VM Git commits, build and test", (HOST / "kata-blocked").exists)
    try:
        files("replace", "source.py", "--revision", revision, data=b"late write")
    except subprocess.CalledProcessError as err:
        assert b"412 Precondition Failed" in err.stderr and b"stale_revision" in err.stderr
    else:
        raise AssertionError("stale API writer replaced Firecracker's edit")
    assert files("read", "source.py") == b"print(6 * 7)\n"
    print("Both VMs saw the live socket edit and the API rejected the stale write")
    assert files("read", "target/result") == b"42\n"
    assert_locked(HOST / "guard")
    print("Kata and Firecracker committed, ran git fsck, built and tested")

    # Kill a real VMM while it holds all three locks. The kernel releases the
    # session locks. A stale pathname needs explicit Git recovery.
    crashed = clients.children.pop("firecracker")
    crashed.kill()
    assert crashed.wait(timeout=10) == -signal.SIGKILL
    clients.wait("lock release after VMM death", try_lock)
    assert lock.read_bytes() == b""
    lock.unlink()
    (HOST / "restart").touch()
    if HYBRID.is_socket():
        HYBRID.unlink()
    clients.firecracker()
    clients.wait("fresh Firecracker boot", (HOST / "firecracker-reconnected").exists)
    assert files("read", "firecracker-reconnected") != first
    (HOST / "finish").touch()
    for name in names[:2]:
        assert clients.children[name].wait(timeout=30) == 0, name
    assert files("read", "source.py") == b"print(6 * 7)\n"
    print("Firecracker crash, Git lockfile cleanup and reconnect passed")


def restore(daemon: Daemon) -> None:
    # All writers, the API and broker have stopped before taking a checkpoint.
    checkpoint = daemon.call("checkpoint", view="main")["checkpoint"]
    (daemon.view() / "source.py").write_bytes(b"later")
    daemon.call("restore", checkpoint=checkpoint, view="restored")
    root = daemon.view("restored")
    assert (root / "source.py").read_bytes() == b"print(6 * 7)\n"
    assert not list((root / "target").iterdir())
    git = ["git", "-c", f"safe.directory={root}"]
    subprocess.run([*git, "fsck", "--full"], cwd=root, check=True, timeout=15)
    count = subprocess.check_output([*git, "rev-list", "--count", "HEAD"], cwd=root)
    assert count.strip() == b"2"
    first = subprocess.check_output([*git, "show", "HEAD^:source.py"], cwd=root, timeout=15)
    assert first == b"print(2)\n"
    print("Restored project with both Git commits and empty build directory")


def compare(clients: Guests, baseline: Path, samples: int) -> None:
    # Keep the locked inode distinct from the path replaced by rename.
    replace = baseline / "replace"
    replace.write_bytes(b"old")
    with (baseline / "guard").open("x+b") as guard:
        os.fchown(guard.fileno(), UID, UID)
        (HOST / "native-fixture").touch()
        clients.wait("native descriptor", (HOST / "native-open").exists)
        fcntl.lockf(guard, fcntl.LOCK_EX)
        fcntl.flock(guard, fcntl.LOCK_EX)
        publish(replace, b"new")
        (HOST / "native-locked").touch()
        result = HOST / "native-locks.json"
        clients.wait("Kata virtio-fs lock probes", result.exists)
        locks = json.loads(result.read_bytes())
        assert set(locks) == {"flock", "lockf"}
        print("Kata virtio-fs attempts while host holds both locks", locks)

    trials: dict[str, dict[str, list[int]]] = {}
    for label, root in (("host-direct", baseline), ("host-fuse", HOST)):
        trials[label] = json.loads(
            subprocess.check_output(
                [sys.executable, "guest.py", "measure", root / label, str(samples)],
                env={**os.environ, "HOME": "/tmp"},
                user=UID,
                group=UID,
                extra_groups=[],
                timeout=120,
            )
        )
    for label in ("kata-virtiofs", "kata-vsock", "firecracker-vsock"):
        (HOST / f"start-{label}").touch()
        result = HOST / f"{label}.json"
        clients.wait(label, result.exists, timeout=120)
        trials[label] = json.loads(result.read_bytes())
    (HOST / "finish").touch()
    for name in ("kata", "firecracker"):
        assert clients.children[name].wait(timeout=30) == 0, name
    # Reject partial samples and verify the last replacement through the host.
    print("path operation n p50-ms p95-ms p99-ms")
    for label, trial in trials.items():
        assert trial.keys() == {"stat", "open-read-close", "write-sync-rename", "git-status"}
        root = baseline if label in ("host-direct", "kata-virtiofs") else HOST
        assert (root / label / "scratch").read_bytes() == bytes([samples % 64]) * 4096
        for op, values in trial.items():
            n = len(values)
            assert n == (max(10, samples // 10) if op == "git-status" else samples)
            assert min(values) > 0
            ordered = sorted(values)
            tail = [ordered[(n * p - 1) // 100] / 1e6 for p in (50, 95, 99)]
            print(label, op, n, *(f"{x:.3f}" for x in tail))
    filesystem = subprocess.check_output(["stat", "-f", "-c", "%T", baseline], text=True).strip()
    report = {
        "filesystem": filesystem,
        "kernel": os.uname().release,
        "bytes": 4096,
        "tracked": 64,
        "kata_vmm": KATA_VMM,
        "virtiofsd": clients.virtiofsd,
        "virtio_fs_cache": "never",
        "kata_virtiofs_against_host_locks": locks,
        "samples_ns": trials,
    }
    path = Path("results") / f"{time.strftime('%Y%m%d-%H%M%S')}-{KATA_VMM}-{filesystem}-guests.json"
    path.parent.mkdir(exist_ok=True)
    with path.open("x") as output:
        json.dump(report, output, indent=2)
        output.write("\n")
    print(f"Verified guest measurements in bench/{path}")


def main() -> None:
    assert Path("/job/command").is_file() and Path("/dev/kvm").is_char_device()
    RUN.mkdir()
    HOST.mkdir()
    samples = int(os.getenv("GUEST_SAMPLES", "0"))
    if not 0 <= samples <= 1000:
        raise ValueError("GUEST_SAMPLES must be 0 to 1000")
    base = Path(os.environ["AGENTFS_VOLUME"]) / "test-guests"
    base.mkdir()
    baseline = base / "native"
    for directory in (RUN / "user", baseline):
        directory.mkdir(mode=0o700)
        os.chown(directory, UID, UID)
    daemon = Daemon(base)
    with ExitStack() as cleanup:
        cleanup.callback(daemon.stop)
        daemon.start()
        daemon.call("create", uid=UID, gid=UID, build=["target"])
        view = daemon.view()
        clients = cleanup.enter_context(Guests())
        clients.api(view)
        files("create", "input", data=b"before boot")
        assert files("read", "input") == b"before boot"
        print("API visible before guest boot")
        files("create", "source.py", data=b"print(0)\n")
        files("create", "guard", data=b"lock")
        files(
            "create",
            "Makefile",
            data=b"test:\n\tpython3 source.py >target/result\n\ttest $$(cat target/result) = 42\n",
        )
        if samples:
            files("create", "samples", data=str(samples).encode())
        clients.mount(view, clients.kata(baseline))
        clients.firecracker()
        if samples:
            compare(clients, baseline, samples)
            return
        project(clients)
        clients.close()
        restore(daemon)


if __name__ == "__main__":
    try:
        main()
    except BaseException:
        for name in ("api", "containerd", "kata", "broker", "host", "firecracker"):
            log = JOB / f"{name}.log"
            if log.is_file():
                print(f"{name} tail\n" + log.read_bytes()[-2000:].decode(errors="replace"))
        raise
