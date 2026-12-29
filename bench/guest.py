"""Run as the trusted mount helper in the isolated Kata and Firecracker test images."""

import ctypes
import errno
import fcntl
import json
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path("/workspace")
PORT = 4520
UID = 1000


def connect() -> subprocess.Popen[bytes]:
    # The broker binds the sandbox's endpoint after the runtime assigns it.
    deadline = time.monotonic() + 45
    while time.monotonic() < deadline:
        relay = subprocess.Popen(["/bin/viewfs", "mount", str(ROOT), f"vsock:2:{PORT}"])
        while relay.poll() is None:
            if ROOT.is_mount():
                return relay
            if time.monotonic() >= deadline:
                relay.kill()
                relay.wait()
                break
            time.sleep(0.05)
        time.sleep(0.25)
    raise TimeoutError("guest FUSE mount")


def guest(name: str) -> None:
    print(f"guest {name} boot {Path('/proc/sys/kernel/random/boot_id').read_text().strip()}")
    relay = connect()
    try:
        # Only the trusted helper mounts the view. Run project tools as the agent.
        subprocess.run(
            [sys.executable, "-u", __file__, "probe", name],
            cwd=ROOT,
            user=UID,
            group=UID,
            extra_groups=[],
            check=True,
            timeout=720,
        )
    finally:
        relay.terminate()
        relay.wait(timeout=5)
    print(f"guest {name} completed")


def wait_for(name: str, timeout: int = 120) -> None:
    deadline = time.monotonic() + timeout
    while not (ROOT / name).exists():
        if time.monotonic() >= deadline:
            raise TimeoutError(name)
        time.sleep(0.025)


def publish(path: Path, data: bytes) -> None:
    temp = path.with_suffix(".new")
    with temp.open("xb") as output:
        output.write(data)
        output.flush()
        os.fsync(output.fileno())
    temp.replace(path)


def exclusive(folder: Path, name: str) -> None:
    try:
        with (folder / "winner").open("x") as entry:
            entry.write(name)
        result = "won"
    except FileExistsError:
        result = "lost"
    publish(folder / f"{name}.result", result.encode())


def assert_locked(path: Path) -> None:
    with path.open("r+b") as fd:
        for lock in (fcntl.lockf, fcntl.flock):
            try:
                lock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            raise AssertionError(f"acquired an existing {lock.__name__} lock")


def git(*args: str, busy: bool = False) -> bytes:
    command = ["git", "-c", "user.name=Guest", "-c", "user.email=guest@example.org", *args]
    result = subprocess.run(command, capture_output=True, timeout=30)
    if busy:
        assert result.returncode and b"index.lock" in result.stderr, result
    elif result.returncode:
        raise RuntimeError(f"{args} failed: {result.stderr!r}")
    return result.stdout.strip()


def kata_work() -> None:
    git("init", "-q", "-b", "main")
    git("add", "source.py", "Makefile")
    git("commit", "-qm", "Kata starts the project")
    # Hold a real lockfile while Git in the other VM attempts to update the index.
    lock = ROOT / ".git/index.lock"
    with lock.open("xb"):
        (ROOT / "index-held").touch()
        wait_for("git-busy")
        wait_for("host-busy")
    lock.unlink()
    (ROOT / "index-free").touch()
    wait_for("committed")
    assert git("log", "-1", "--format=%s") == b"Firecracker updates the project"
    git("fsck", "--full")
    subprocess.run(["make", "test"], timeout=20, check=True)
    (ROOT / "built").touch()
    wait_for("firecracker-locked")
    assert_locked(ROOT / "guard")
    (ROOT / "kata-blocked").touch()
    wait_for("firecracker-reconnected")
    assert (ROOT / "after-restart").read_text() == "persisted"


def firecracker_work() -> None:
    wait_for("index-held")
    git("add", "source.py", busy=True)
    (ROOT / "git-busy").touch()
    wait_for("index-free")
    publish(ROOT / "source.py", b"print(6 * 7)\n")
    git("add", "source.py")
    git("commit", "-qm", "Firecracker updates the project")
    (ROOT / "committed").touch()
    wait_for("built")
    assert (ROOT / "target/result").read_text() == "42\n"
    with (ROOT / "guard").open("r+b") as guard:
        fcntl.lockf(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        publish(ROOT / "after-restart", b"persisted")
        # Crash with a Git lockfile and both advisory locks outstanding.
        with (ROOT / ".git/index.lock").open("xb"):
            (ROOT / "firecracker-locked").touch()
            wait_for("unexpected-resume")
            raise AssertionError("expected the VMM to be killed")


def measure(folder: Path, samples: int) -> dict[str, list[int]]:
    """Run the same single-client calls inside the guests and on the host."""
    folder.mkdir()
    data = [bytes([i]) * 4096 for i in range(64)]
    paths = [folder / f"file-{i}" for i in range(len(data))]
    for path, content in zip(paths, data, strict=True):
        path.write_bytes(content)
    subprocess.run(["git", "init", "-q"], check=True, cwd=folder)
    subprocess.run(["git", "add", "."], check=True, cwd=folder)
    scratch = folder / "scratch"
    scratch.write_bytes(b"")
    timings: dict[str, list[int]] = {
        "stat": [],
        "open-read-close": [],
        "write-sync-rename": [],
        "git-status": [],
    }
    for i in range(samples + 1):
        index = i % len(paths)
        path = paths[index]
        start = time.perf_counter_ns()
        info = path.stat()
        elapsed = time.perf_counter_ns() - start
        assert info.st_size == len(data[index])
        if i:
            timings["stat"].append(elapsed)
        start = time.perf_counter_ns()
        content = path.read_bytes()
        elapsed = time.perf_counter_ns() - start
        assert content == data[index]
        if i:
            timings["open-read-close"].append(elapsed)
        start = time.perf_counter_ns()
        publish(scratch, content)
        elapsed = time.perf_counter_ns() - start
        assert scratch.read_bytes() == content
        if i:
            timings["write-sync-rename"].append(elapsed)
    for i in range(max(10, samples // 10) + 1):
        start = time.perf_counter_ns()
        state = subprocess.check_output(
            ["git", "--no-optional-locks", "status", "--porcelain", "-uno"], cwd=folder, timeout=20
        )
        elapsed = time.perf_counter_ns() - start
        assert len(state.splitlines()) == len(data)
        if i:
            timings["git-status"].append(elapsed)
    return timings


def native_probe(root: Path) -> None:
    """Distinguish host-visible advisory locks from guest-local locking."""
    wait_for("native-fixture")
    with (root / "replace").open("rb") as old:
        (ROOT / "native-open").touch()
        wait_for("native-locked")
        assert old.read() == b"old"
        assert (root / "replace").read_bytes() == b"new"
    try:
        (root / "guard").touch(exist_ok=False)
    except FileExistsError:
        pass
    else:
        raise AssertionError("exclusive create ignored an existing file")

    results = {}
    for lock in (fcntl.lockf, fcntl.flock):
        with (root / "guard").open("r+b") as fd:
            try:
                lock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as error:
                if error.errno in (errno.EACCES, errno.EAGAIN):
                    results[lock.__name__] = "blocked"
                elif error.errno in (errno.ENOSYS, errno.EOPNOTSUPP, errno.ENOLCK):
                    results[lock.__name__] = "unsupported"
                else:
                    raise
            else:
                results[lock.__name__] = "acquired"
    publish(ROOT / "native-locks.json", json.dumps(results).encode())


def transport(name: str, samples: int) -> None:
    # Verify the mount types instead of inferring them from the runtime name.
    mountinfo = Path("/proc/self/mountinfo").read_text().splitlines()
    mounts = [(name + "-vsock", ROOT, "fuse.viewfs")]
    if name == "kata":
        mounts.insert(0, ("kata-virtiofs", Path("/baseline"), "virtiofs"))
    for label, root, expected in mounts:
        found = [
            line.split(" - ")[1].split()[0] for line in mountinfo if line.split()[4] == str(root)
        ]
        assert expected in found, (label, found)
        if expected == "virtiofs":
            native_probe(root)
        wait_for("start-" + label, timeout=600)
        result = measure(root / label, samples)
        print(f"{label} completed at {root} on {expected}")
        publish(ROOT / (label + ".json"), json.dumps(result).encode())
    wait_for("finish", timeout=600)


def probe(name: str) -> None:
    assert os.geteuid() == UID
    assert (ROOT / "input").read_bytes() == b"before boot"
    if (ROOT / "samples").exists():
        transport(name, int((ROOT / "samples").read_text()))
        return
    identity = Path("/proc/sys/kernel/random/boot_id").read_bytes()
    if name == "firecracker" and (ROOT / "restart").exists():
        assert identity != (ROOT / "firecracker.ready").read_bytes()
        assert git("rev-list", "--count", "HEAD") == b"2"
        git("fsck", "--full")
        publish(ROOT / "firecracker-reconnected", identity)
    else:
        with (ROOT / "source.py").open("rb") as old:
            publish(ROOT / f"{name}.ready", identity)
            wait_for("begin")
            assert old.read() == b"print(0)\n"
            assert (ROOT / "source.py").read_bytes() == b"print(1)\n"
            assert_locked(ROOT / "guard")
            exclusive(ROOT, name)
        wait_for("project")
        # The host API published this edit while both guests were mounted.
        assert (ROOT / "source.py").read_bytes() == b"print(2)\n"
        if name == "kata":
            kata_work()
        else:
            firecracker_work()
    wait_for("finish")


if __name__ == "__main__":
    if sys.argv[1] == "measure":
        print(json.dumps(measure(Path(sys.argv[2]), int(sys.argv[3]))))
    elif sys.argv[1] == "probe":
        probe(sys.argv[2])
    else:
        guest(sys.argv[1])
        if os.getpid() == 1:
            os.sync()
            ctypes.CDLL(None).reboot(0x01234567)  # LINUX_REBOOT_CMD_RESTART
