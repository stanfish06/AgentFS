"""Runs the daemon for a test, talks to it and starts processes in sandboxes."""

import fcntl
import json
import os
import signal
import socket
import subprocess
import threading
import time
from collections.abc import Callable, Sequence
from pathlib import Path
from typing import Any

import pytest

REAL_ROOT = os.getuid() == 0 and (
    Path("/proc/self/uid_map").read_text().split() == ["0", "0", "4294967295"]
)
XFS = (
    REAL_ROOT
    and "AGENTFS_VOLUME" in os.environ
    and subprocess.check_output(
        ["stat", "-f", "-c", "%T", os.environ["AGENTFS_VOLUME"]], text=True
    ).strip()
    == "xfs"
)
AGENTFS = Path(__file__).parents[2] / "zig-out/bin/agentfs"
CGROUPS = Path("/sys/fs/cgroup")
# Agents run as an ordinary user
AGENT = 1000
# Inode number of the top folder of a subvolume
SUBVOLUME_ROOT = 256
FICLONE = 0x40049409


def check_build_folder(folder: Path) -> None:
    assert folder.is_dir() and not folder.is_symlink()
    if not XFS:
        assert folder.stat().st_ino == SUBVOLUME_ROOT


class Refused(Exception):
    """The daemon answered with an error. str() is its name."""

    def __init__(self, answer: dict[str, Any]) -> None:
        super().__init__(answer["error"])
        self.view: str | None = answer.get("view")
        self.path: str | None = answer.get("path")
        self.folders: list[str] = answer.get("folders", [])
        self.message: str = answer.get("message", "")


def refusal(call: Callable[[], object]) -> Refused:
    """The error that a request has to end with."""
    with pytest.raises(Refused) as caught:
        call()
    return caught.value


def refused(call: Callable[[], object]) -> str:
    """Its name."""
    return str(refusal(call))


def wait_for(path: Path) -> None:
    deadline = time.monotonic() + 10
    while not path.exists():
        assert time.monotonic() < deadline, f"no {path}"
        time.sleep(0.005)


def delete_subvolumes(folder: Path) -> None:
    """Delete every subvolume below a folder, innermost first."""
    if XFS:
        return
    for here, _, _ in os.walk(folder, topdown=False):
        if Path(here).stat().st_ino == SUBVOLUME_ROOT:
            subprocess.run(["btrfs", "-q", "subvolume", "delete", here], check=True)


class Daemon:
    def __init__(self, folder: Path) -> None:
        self.store = folder / "store"
        self.store.mkdir()
        self.program = AGENTFS
        self.socket = Path(f"/run/agentfs-test-{os.getpid()}.sock")
        self.log = folder / "daemon.log"
        self._local = threading.local()
        self.is_running = False

    def launch(self) -> None:
        """Start the process without waiting until it answers."""
        command = [self.program, "serve", "--store", self.store, "--socket", self.socket]
        # A killed daemon leaves its socket file
        self.socket.unlink(missing_ok=True)
        with self.log.open("a") as log:
            self.process = subprocess.Popen(command, stderr=log)
        self.is_running = True
        self._local = threading.local()

    def start(self) -> None:
        self.launch()
        deadline = time.monotonic() + 10
        while True:
            try:
                self.connect().close()
                return
            except OSError:
                if self.process.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError(self.log.read_text()) from None
                time.sleep(0.005)

    def stop(self, sig: signal.Signals = signal.SIGTERM) -> int:
        """Returns 0 when it ended well, and also when it was not running."""
        if not self.is_running:
            return 0
        self.is_running = False
        self.process.send_signal(sig)
        return self.process.wait(timeout=10)

    def connect(self) -> socket.socket:
        connection = socket.socket(socket.AF_UNIX)
        connection.connect(str(self.socket))
        return connection

    def call(self, op: str, workspace: str | None = "w", **fields: object) -> Any:
        """Send one request. Each thread keeps a connection of its own."""
        if not hasattr(self._local, "connection"):
            self._local.connection = self.connect()
            self._local.answers = self._local.connection.makefile()
        request = {"op": op, "workspace": workspace, **fields}
        self._local.connection.sendall(json.dumps(request).encode() + b"\n")
        line = self._local.answers.readline()
        if not line:
            raise ConnectionError("the daemon hung up")
        answer = json.loads(line)
        if not answer["ok"]:
            raise Refused(answer)
        return answer.get("result")

    def view(self, name: str = "main", workspace: str = "w") -> Path:
        return self.store / "workspaces" / workspace / "views" / name

    def saved(self, checkpoint: str, workspace: str = "w") -> Path:
        view, number = checkpoint.split("@")
        return self.store / "workspaces" / workspace / "checkpoints" / view / number

    def branch(self, name: str, parent: str = "main") -> Path:
        self.call("branch", **{"from": parent}, view=name)
        return self.view(name)

    def leftovers(self) -> list[Path]:
        """What an unfinished request left behind."""
        places = (".*", "*/.*", "*/*/.*", "*/steps/*", "*/checkpoints/*/.*", "*/views/*/.agentfs*")
        return [path for place in places for path in self.store.glob(f"workspaces/{place}")]


class Sandbox:
    """A cgroup with processes that work in a view as an ordinary user."""

    def __init__(self, name: str) -> None:
        self.cgroup = CGROUPS / f"agentfs-test-{os.getpid()}-{name}"
        self.cgroup.mkdir()

    def run(
        self, command: Sequence[str | Path], folder: Path, keep: Sequence[int] = ()
    ) -> subprocess.Popen[bytes]:
        def enter() -> None:
            (self.cgroup / "cgroup.procs").write_text(str(os.getpid()))
            # Only root can reach the store, so enter the view before giving up root
            os.chdir(folder)
            os.setgid(AGENT)
            os.setuid(AGENT)

        return subprocess.Popen(command, preexec_fn=enter, pass_fds=keep)

    @property
    def frozen(self) -> bool:
        return (self.cgroup / "cgroup.freeze").read_text().strip() == "1"

    def kill(self) -> None:
        """End every process, also when they are paused."""
        (self.cgroup / "cgroup.kill").write_text("1")
        while (self.cgroup / "cgroup.procs").read_text():
            time.sleep(0.005)

    def close(self) -> None:
        (self.cgroup / "cgroup.freeze").write_text("0")
        self.kill()
        self.cgroup.rmdir()


class Disk:
    """A disposable image of the tested filesystem. Copy its blocks while mounted to
    recover only the data already written at the instant of a simulated power loss."""

    def __init__(self, folder: Path) -> None:
        self.image, self.mounted = folder / "disk", folder / "mounted"
        self.mounted.mkdir()
        with self.image.open("wb") as file:
            file.truncate(512 << 20)
        format_command = ["mkfs.xfs", "-q", "-m", "reflink=1"] if XFS else ["mkfs.btrfs", "-q"]
        subprocess.run([*format_command, self.image], check=True)
        self.mount()
        self.daemon = Daemon(self.mounted)

    def mount(self) -> None:
        # Keep Btrfs from committing periodically during the test.
        kind, options = ("xfs", "loop") if XFS else ("btrfs", "loop,commit=3000")
        command = ["mount", "-t", kind, "-o", options, self.image, self.mounted]
        subprocess.run(command, check=True)

    def unmount(self) -> None:
        subprocess.run(["umount", self.mounted], check=True)

    def copy(self, name: str) -> Path:
        made = self.image.with_name(name)
        with self.image.open("rb") as source, made.open("wb") as target:
            fcntl.ioctl(target, FICLONE, source.fileno())
        return made
