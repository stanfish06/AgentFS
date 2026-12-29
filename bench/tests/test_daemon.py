"""Behaviour of the daemon on Btrfs and XFS. Needs real root for cgroups and trusted
attributes, so it runs in the test VM."""

import mmap
import os
import random
import shutil
import signal
import struct
import subprocess
import sys
import time
from array import array
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from .daemon import (
    AGENT,
    AGENTFS,
    REAL_ROOT,
    XFS,
    Daemon,
    Disk,
    Refused,
    Sandbox,
    check_build_folder,
    refused,
)

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)

Tree = dict[str, bytes]


def read_tree(folder: Path) -> Tree:
    """Files with their content, and folders, by path."""
    found: Tree = {}
    for here, folders, files in os.walk(folder):
        for name in folders:
            found[str((Path(here) / name).relative_to(folder)) + "/"] = b""
        for name in files:
            path = Path(here) / name
            found[str(path.relative_to(folder))] = path.read_bytes()
    return found


# --- views and checkpoints ---


def test_create_branch_checkpoint_restore(daemon: Daemon) -> None:
    made = daemon.call("create", uid=AGENT, gid=AGENT)
    main = Path(made["path"])
    assert main.stat().st_uid == AGENT and Path(made["packages"]).stat().st_uid == AGENT
    (main / "a.txt").write_text("one")
    first = daemon.call("checkpoint", view="main", note='step "1"')["checkpoint"]
    (main / "a.txt").write_text("two")
    opened = daemon.call("branch", **{"from": "main"}, view="child")
    child = Path(opened["path"])
    (child / "a.txt").write_text("three")
    (main / "b.txt").write_text("new")

    assert read_tree(child) == {"a.txt": b"three"}
    assert read_tree(main) == {"a.txt": b"two", "b.txt": b"new"}
    assert read_tree(daemon.saved(opened["base"])) == {"a.txt": b"two"}
    old = daemon.call("restore", checkpoint=first, view="old")
    assert read_tree(Path(old["path"])) == {"a.txt": b"one"}
    (Path(old["path"]) / "c.txt").write_text("writable")

    views = {view["view"]: view["base"] for view in daemon.call("views")}
    assert views == {"main": None, "child": opened["base"], "old": first}
    listed = daemon.call("checkpoints", view="main")
    assert [each["checkpoint"] for each in listed] == ["main@1", "main@2"]
    assert [each["note"] for each in listed] == ['step "1"', "branch child"]
    assert abs(listed[0]["created_ms"] / 1000 - time.time()) < 60
    assert daemon.call("workspaces", None) == ["w"]


@pytest.mark.skipif(XFS, reason="Btrfs enforces read-only snapshots even for host root")
def test_checkpoints_cannot_be_changed(daemon: Daemon) -> None:
    daemon.call("create")
    (daemon.view() / "a").write_text("a")
    saved = daemon.saved(daemon.call("checkpoint", view="main")["checkpoint"])
    with pytest.raises(OSError, match="Read-only"):
        (saved / "a").write_text("b")


def test_discard_keeps_the_files_recoverable(daemon: Daemon) -> None:
    daemon.call("create", build=["target"])
    daemon.call("branch", **{"from": "main"}, view="child")
    (daemon.view("child") / "work").write_text("unsaved")
    last = daemon.call("discard", view="child")["checkpoint"]
    assert not daemon.view("child").exists()
    assert refused(lambda: daemon.call("checkpoint", view="child")) == "UnknownView"
    back = daemon.call("restore", checkpoint=last, view="child")
    assert (Path(back["path"]) / "work").read_text() == "unsaved"
    # Numbers go on, so an old name never means something new
    assert daemon.call("checkpoint", view="child")["checkpoint"] == "child@2"


def test_forget(daemon: Daemon) -> None:
    daemon.call("create")
    first = daemon.call("checkpoint", view="main")["checkpoint"]
    base = daemon.call("branch", **{"from": "main"}, view="child")["base"]
    assert refused(lambda: daemon.call("forget", checkpoint=base)) == "CheckpointInUse"
    daemon.call("forget", checkpoint=first)
    assert refused(lambda: daemon.call("forget", checkpoint=first)) == "UnknownCheckpoint"
    assert (
        refused(lambda: daemon.call("restore", checkpoint=first, view="x")) == "UnknownCheckpoint"
    )
    daemon.call("discard", view="child")
    # A view without a parent keeps one checkpoint that the next one goes on from
    assert refused(lambda: daemon.call("forget", checkpoint=base)) == "CheckpointInUse"
    assert daemon.call("checkpoint", view="main")["checkpoint"] == "main@3"
    daemon.call("forget", checkpoint=base)
    assert [each["checkpoint"] for each in daemon.call("checkpoints", view="main")] == ["main@3"]


# --- build folders ---


def test_build_folders(daemon: Daemon) -> None:
    daemon.call("create", build=["target", "web/dist"], uid=AGENT, gid=AGENT)
    main = daemon.view()
    assert (main / "target").stat().st_uid == AGENT
    (main / "target/app").write_text("built")
    (main / "web").mkdir()
    os.chown(main / "web", AGENT, AGENT)
    saved = daemon.saved(daemon.call("checkpoint", view="main")["checkpoint"])
    # A nested Btrfs subvolume leaves a stub, XFS omits excluded directories.
    expected = {"web/": b""} if XFS else {"target/": b"", "web/": b"", "web/dist/": b""}
    assert read_tree(saved) == expected
    # web/ appeared later, and so did its build folder
    check_build_folder(main / "web/dist")
    assert (main / "web/dist").stat().st_uid == AGENT

    child = Path(daemon.call("branch", **{"from": "main"}, view="child")["path"])
    assert (child / "target/app").read_text() == "built"
    (child / "target/app").write_text("built again")
    assert (main / "target/app").read_text() == "built"
    old = Path(daemon.call("restore", checkpoint="main@1", view="old")["path"])
    assert read_tree(old) == {"target/": b"", "web/": b"", "web/dist/": b""}
    (old / "target/app").write_text("writable")


def test_build_folder_recreated_by_a_tool(daemon: Daemon) -> None:
    daemon.call("create", build=["target"])
    main = daemon.view()
    shutil.rmtree(main / "target")
    (main / "target/deep/er").mkdir(parents=True)
    (main / "target/deep/app").write_text("built")
    (main / "keep").write_text("kept")
    base = daemon.call("branch", **{"from": "main"}, view="child")["base"]
    assert read_tree(daemon.saved(base)) == {"keep": b"kept"}
    assert (daemon.view("child") / "target/deep/app").read_text() == "built"
    assert (main / "target/deep/app").read_text() == "built"
    if not XFS:
        with pytest.raises(OSError, match="Read-only"):
            (daemon.saved(base) / "x").write_text("")


# --- hostile workspaces ---


def test_links_do_not_lead_out_of_a_view(daemon: Daemon, volume: Path) -> None:
    outside = volume / "outside"
    (outside / "dist").mkdir(parents=True)
    (outside / "dist/file").write_text("precious")
    daemon.call("create", build=["web/dist", "target"])
    main = daemon.view()
    (main / "web").symlink_to(outside)
    (main / "target").rmdir()
    (main / "target").symlink_to(outside / "dist")
    base = daemon.call("branch", **{"from": "main"}, view="child")["base"]
    daemon.call("restore", checkpoint=base, view="old")
    daemon.call("discard", view="child")
    assert read_tree(outside) == {"dist/": b"", "dist/file": b"precious"}
    # A link is a file like any other
    assert (daemon.saved(base) / "target").readlink() == outside / "dist"


@pytest.mark.skipif(XFS, reason="requires Btrfs subvolumes")
def test_subvolume_made_by_an_agent_is_not_lost_silently(daemon: Daemon) -> None:
    daemon.call("create", build=["target"])
    nested = daemon.view() / "deep/own"
    nested.parent.mkdir()
    subprocess.run(["btrfs", "-q", "subvolume", "create", nested], check=True)
    assert refused(lambda: daemon.call("checkpoint", view="main")) == "NestedSubvolume"
    assert refused(lambda: daemon.call("branch", **{"from": "main"}, view="c")) == "NestedSubvolume"
    assert refused(lambda: daemon.call("discard", view="main")) == "NestedSubvolume"
    assert [view["view"] for view in daemon.call("views")] == ["main"]
    # Inside a build folder it is build output, and goes with the view
    subprocess.run(["btrfs", "-q", "subvolume", "delete", nested], check=True)
    inside = daemon.view() / "target/a/b"
    inside.parent.mkdir()
    subprocess.run(["btrfs", "-q", "subvolume", "create", inside], check=True)
    daemon.call("discard", view="main")
    assert daemon.call("views") == []


@pytest.mark.skipif(XFS, reason="requires Btrfs subvolumes")
def test_subvolume_above_a_build_folder(daemon: Daemon) -> None:
    """The build folder inside must not stand in for the subvolume around it."""
    daemon.call("create", build=["web/dist"], uid=AGENT, gid=AGENT)
    subprocess.run(["btrfs", "-q", "subvolume", "create", daemon.view() / "web"], check=True)
    (daemon.view() / "web/source").write_text("precious")
    for request in ({"op": "checkpoint"}, {"op": "discard"}):
        with pytest.raises(Refused, match="NestedSubvolume") as caught:
            daemon.call(**request, view="main")
        assert caught.value.folders == ["web"]
    assert (daemon.view() / "web/source").read_text() == "precious"


@pytest.mark.skipif(XFS, reason="only Btrfs subvolumes need special handling after a rename")
def test_renamed_build_folder(daemon: Daemon) -> None:
    daemon.call("create", build=["target"])
    main = daemon.view()
    (main / "target").rename(main / "target.old")
    with pytest.raises(Refused, match="NestedSubvolume") as caught:
        daemon.call("checkpoint", view="main")
    assert caught.value.folders == ["target.old"]
    (main / "target.old").rmdir()
    daemon.call("checkpoint", view="main")
    (main / "target").rename(main / "target.old")
    assert daemon.call("discard", view="main", force=True)["checkpoint"] is None
    assert daemon.call("views") == []


@pytest.mark.skipif(XFS, reason="requires the Btrfs subvolume read-only property")
def test_view_made_read_only_by_its_owner(
    daemon: Daemon, sandbox: Callable[[str], Sandbox]
) -> None:
    daemon.call("create", build=["target"], uid=AGENT, gid=AGENT)
    command = ["btrfs", "property", "set", "-t", "subvol", ".", "ro", "true"]
    assert sandbox("owner").run(command, daemon.view()).wait() == 0
    with pytest.raises(OSError, match="Read-only"):
        (daemon.view() / "x").write_text("")
    daemon.call("checkpoint", view="main")
    daemon.call("discard", view="main")
    assert daemon.call("views") == []


# Each fills the current folder, a build folder, with something that is hard to delete
HOSTILE = {
    "subvolumes nested 200 deep": """
for _ in range(200):
    create("a")
    os.chdir("a")
""",
    "a subvolume in a read-only one": """
create("a")
create("a/b")
subprocess.run(["btrfs", "property", "set", "-t", "subvol", "a", "ro", "true"], check=True)
""",
    "a subvolume below a path that is too long": """
for _ in range(30):
    os.mkdir("x" * 250)
    os.chdir("x" * 250)
create("a")
""",
    "ordinary folders nested 20,000 deep": """
for _ in range(20_000):
    os.mkdir("a")
    os.chdir("a")
""",
}
HOSTILE_START = """
import os, subprocess
def create(name):
    subprocess.run(["btrfs", "-q", "subvolume", "create", name], check=True)
"""


@pytest.mark.parametrize("content", HOSTILE)
@pytest.mark.parametrize("ordinary", [False, True], ids=["subvolume", "ordinary"])
def test_build_folder_that_is_hard_to_delete(
    daemon: Daemon, sandbox: Callable[[str], Sandbox], content: str, ordinary: bool
) -> None:
    if XFS and (not ordinary or "subvolume" in content):
        pytest.skip("requires Btrfs subvolumes")
    daemon.call("create", build=["target"], uid=AGENT, gid=AGENT)
    target = daemon.view() / "target"
    if ordinary:
        target.rmdir()
        target.mkdir()
        os.chown(target, AGENT, AGENT)
    command = [sys.executable, "-c", HOSTILE_START + HOSTILE[content]]
    assert sandbox("hostile").run(command, target).wait() == 0
    started = time.monotonic()
    if ordinary and "20,000" not in content:
        # Subvolumes in an ordinary folder are the view's own, so it cannot be saved whole
        assert refused(lambda: daemon.call("checkpoint", view="main")) == "NestedSubvolume"
    else:
        daemon.call("checkpoint", view="main")
    daemon.call("discard", view="main", force=True)
    assert time.monotonic() - started < 20
    assert daemon.call("views") == [] and daemon.leftovers() == []


def test_a_fault_in_one_workspace_does_not_stop_the_others(
    daemon: Daemon, sandbox: Callable[[str], Sandbox]
) -> None:
    daemon.call("create", "broken")
    daemon.call("create")
    busy = sandbox("busy")
    daemon.call("attach", view="main", cgroup=str(busy.cgroup))
    daemon.stop(signal.SIGKILL)
    (daemon.store / "workspaces/broken/policy.json").write_text("{")
    # As a daemon killed during a checkpoint leaves it
    history = daemon.saved("main@1").parent
    os.setxattr(history, "trusted.agentfs.frozen", f"{busy.cgroup}\n".encode())
    (busy.cgroup / "cgroup.freeze").write_text("1")
    daemon.start()
    assert not busy.frozen
    daemon.call("checkpoint", view="main")
    # The fixture checks that the log is clean, and this fault belongs in it
    assert "workspace broken: cannot" in daemon.log.read_text()
    daemon.log.write_text("")


def test_answers_survive_a_power_loss(disk: Disk) -> None:
    def lose_power(daemon: Daemon) -> None:
        copy = disk.copy("copy")
        assert daemon.stop() == 0
        disk.unmount()
        copy.replace(disk.image)
        disk.mount()
        daemon.start()

    daemon = disk.daemon
    os.sync()
    daemon.start()
    daemon.call("create", build=["target"])
    lose_power(daemon)
    main = daemon.view()
    shutil.rmtree(main / "target")
    (main / "target").mkdir()
    (main / "target/app").write_text("built")
    (main / "keep").write_text("kept")
    daemon.call("branch", **{"from": "main"}, view="child")
    lose_power(daemon)
    assert read_tree(daemon.saved("main@1")) == {"keep": b"kept"}
    assert {view["view"] for view in daemon.call("views")} == {"main", "child"}
    daemon.call("restore", checkpoint="main@1", view="old")
    daemon.call("discard", view="child")
    lose_power(daemon)
    assert {view["view"] for view in daemon.call("views")} == {"main", "old"}
    daemon.call("discard", view="old")
    daemon.call("checkpoint", view="main")
    daemon.call("forget", checkpoint="main@1")
    lose_power(daemon)
    assert [each["checkpoint"] for each in daemon.call("checkpoints", view="main")] == ["main@2"]
    assert daemon.stop() == 0


def test_answers_to_many_agents_survive_a_power_loss(disk: Disk) -> None:
    """Agents that sync at the same moment must not get an answer before the disk has it."""
    daemon = disk.daemon
    daemon.start()
    daemon.call("create")
    agents = [f"agent{number}" for number in range(8)]
    for agent in agents:
        daemon.call("branch", **{"from": "main"}, view=agent)

    def work(agent: str) -> dict[str, Path]:
        copies: dict[str, Path] = {}
        for step in range(30):
            view = f"{agent}-{step}"
            daemon.call("branch", **{"from": agent}, view=view)
            copies[view] = disk.copy(f"copy-{view}")
        return copies

    with ThreadPoolExecutor(len(agents)) as pool:
        copies = {view: copy for made in pool.map(work, agents) for view, copy in made.items()}
    assert daemon.stop() == 0
    disk.unmount()
    lost = []
    for view, copy in copies.items():
        copy.replace(disk.image)
        disk.mount()
        if not daemon.view(view).is_dir():
            lost.append(view)
        disk.unmount()
    assert lost == []


@pytest.mark.parametrize("name", ["", "..", "a/b", ".new-x", "a@1", "x" * 65, "a\n"])
def test_bad_names(daemon: Daemon, name: str) -> None:
    daemon.call("create")
    assert refused(lambda: daemon.call("create", name)) == "InvalidName"
    assert refused(lambda: daemon.call("branch", **{"from": "main"}, view=name)) == "InvalidName"
    assert refused(lambda: daemon.call("restore", checkpoint="main@1", view=name)) == "InvalidName"


def test_refusals(daemon: Daemon) -> None:
    assert refused(lambda: daemon.call("create", build=["../x"])) == "InvalidBuildPath"
    daemon.call("create")
    assert refused(lambda: daemon.call("create")) == "AlreadyExists"
    assert refused(lambda: daemon.call("views", "other")) == "UnknownWorkspace"
    assert refused(lambda: daemon.call("branch", **{"from": "x"}, view="y")) == "UnknownView"
    assert (
        refused(lambda: daemon.call("branch", **{"from": "main"}, view="main")) == "AlreadyExists"
    )
    assert refused(lambda: daemon.call("checkpoint")) == "MissingField"
    assert refused(lambda: daemon.call("checkpoint", view="main", typo=1)) == "InvalidRequest"
    assert refused(lambda: daemon.call("checkpoint", view="main", note="x" * 2000)) == "NoteTooLong"
    assert (
        refused(lambda: daemon.call("restore", checkpoint="main@9", view="x"))
        == "UnknownCheckpoint"
    )
    assert daemon.call("checkpoints", view="main") == []


def test_socket(daemon: Daemon) -> None:
    daemon.call("create")
    assert daemon.socket.stat().st_mode & 0o777 == 0o600
    silent = daemon.connect()  # an idle client holds up nobody
    broken = daemon.connect()
    broken.sendall(b"{]\n" + b"x" * 70_000)
    lines = broken.makefile().read().splitlines()
    assert ["InvalidRequest" in lines[0], "RequestTooLong" in lines[1]] == [True, True]
    several = daemon.connect()
    several.sendall(b'{"op":"workspaces"}\n' * 3)
    stream = several.makefile()
    assert [stream.readline() for _ in range(3)] == ['{"ok":true,"result":["w"]}\n'] * 3
    silent.close()


def test_command_line(daemon: Daemon) -> None:
    def run(*args: str) -> subprocess.CompletedProcess[str]:
        command = [AGENTFS, "--socket", daemon.socket, *args]
        return subprocess.run(command, capture_output=True, text=True, check=False)

    assert run("create", "w", "--build", "target", "--build", "web/dist").returncode == 0
    check_build_folder(daemon.view() / "target")
    done = run("checkpoint", "w", "main", "a note")
    assert done.returncode == 0 and "main@1" in done.stdout
    assert run("branch", "w", "main", "child").returncode == 0
    assert run("restore", "w", "main@1", "child").returncode == 1
    assert run("branch", "w", "main").returncode == 2
    assert run("views", "w", "--uid", "1").returncode == 2


def test_command_line_preserves_shared_log_offset(daemon: Daemon, tmp_path: Path) -> None:
    daemon.call("create")
    command = [AGENTFS, "--socket", daemon.socket, "workspaces"]
    reply = subprocess.check_output(command, timeout=10)
    log = tmp_path / "session.log"
    with log.open("wb", buffering=0) as output:
        output.write(b"before\n")
        subprocess.run(command, stdout=output, check=True, timeout=10)
        output.write(b"after\n")
    assert log.read_bytes() == b"before\n" + reply + b"after\n"


def test_one_daemon_per_store(daemon: Daemon) -> None:
    command = [AGENTFS, "serve", "--store", daemon.store, "--socket", "/run/agentfs-second.sock"]
    second = subprocess.run(command, capture_output=True, text=True, timeout=10, check=False)
    assert second.returncode == 1 and "another daemon" in second.stderr


# --- sandboxes ---

# Writes N to one file and then to a second, and counts finished rounds in shared memory
WRITER = """
import mmap, os, struct, sys
name, shared = sys.argv[1], int(sys.argv[2])
count = mmap.mmap(shared, 8)
log = os.open("log-" + name, os.O_CREAT | os.O_WRONLY | os.O_APPEND)
mark = os.open("mark-" + name, os.O_CREAT | os.O_WRONLY)
number = 0
while True:
    number += 1
    os.write(log, struct.pack("<Q", number))
    os.pwrite(mark, struct.pack("<Q", number), 0)
    count[:] = struct.pack("<Q", number)
"""


class Writer:
    def __init__(self, sandbox: Sandbox, folder: Path, name: str) -> None:
        self.name = name
        shared = os.memfd_create(name)
        os.ftruncate(shared, 8)
        self._count = mmap.mmap(shared, 8)
        command = [sys.executable, "-I", "-c", WRITER, name, str(shared)]
        sandbox.run(command, folder, keep=[shared])
        os.close(shared)
        while self.finished == 0:
            time.sleep(0.005)

    @property
    def finished(self) -> int:
        return struct.unpack("<Q", self._count[:])[0]

    def check(self, saved: Path, before: int, after: int) -> None:
        """A saved state has every write that returned before the request, in order."""
        raw = (saved / f"log-{self.name}").read_bytes()
        log = array("Q", raw)
        assert log == array("Q", range(1, len(log) + 1))
        mark = struct.unpack("<Q", (saved / f"mark-{self.name}").read_bytes())[0]
        assert mark in (len(log), len(log) - 1)
        assert before <= mark <= after + 1


def test_checkpoint_pauses_every_sandbox_of_a_view(
    daemon: Daemon, sandbox: Callable[[str], Sandbox]
) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT)
    sandboxes = [sandbox("a"), sandbox("b")]
    for each in sandboxes:
        daemon.call("attach", view="main", cgroup=str(each.cgroup))
    writers = [Writer(sandboxes[n % 2], daemon.view(), f"{n}") for n in range(8)]
    for number in range(30):
        before = [writer.finished for writer in writers]
        if number % 3:
            taken = daemon.call("checkpoint", view="main")
            name = taken["checkpoint"]
        else:
            taken = daemon.call("branch", **{"from": "main"}, view=f"child-{number}")
            name = taken["base"]
        after = [writer.finished for writer in writers]
        states = [daemon.saved(name)]
        if number % 3 == 0:
            states.append(daemon.view(f"child-{number}"))
        for state in states:
            for writer, low, top in zip(writers, before, after, strict=True):
                writer.check(state, low, top)
        assert 0 < taken["paused_us"] < 1_000_000
        assert not any(each.frozen for each in sandboxes)
    # They still run
    counts = [writer.finished for writer in writers]
    time.sleep(0.2)
    assert all(writer.finished > count for writer, count in zip(writers, counts, strict=True))


def test_sandbox_in_two_views(daemon: Daemon, sandbox: Callable[[str], Sandbox]) -> None:
    """Pauses of both views overlap. The first to end must not wake the sandbox."""
    daemon.call("create", uid=AGENT, gid=AGENT)
    daemon.call("branch", **{"from": "main"}, view="other")
    both = sandbox("both")
    writers = {}
    for view in ("main", "other"):
        daemon.call("attach", view=view, cgroup=str(both.cgroup))
        writers[view] = Writer(both, daemon.view(view), "w")

    def checkpoints(view: str) -> None:
        for _ in range(40):
            before = writers[view].finished
            saved = daemon.saved(daemon.call("checkpoint", view=view)["checkpoint"])
            writers[view].check(saved, before, writers[view].finished)

    with ThreadPoolExecutor(2) as pool:
        list(pool.map(checkpoints, writers))
    assert not both.frozen


def test_attach(daemon: Daemon, sandbox: Callable[[str], Sandbox]) -> None:
    daemon.call("create")
    own = Path(f"/proc/{daemon.process.pid}/cgroup").read_text().strip().removeprefix("0::/")
    outer = "/sys/fs/cgroup/" + own.split("/")[0]
    for bad in (f"/sys/fs/cgroup/{own}", outer, "/sys/fs/cgroup", "/tmp", "/sys/fs/cgroup/none"):
        assert refused(lambda bad=bad: daemon.call("attach", view="main", cgroup=bad)) == (
            "InvalidCgroup"
        )
    one, gone = sandbox("one"), Sandbox("gone")
    daemon.call("branch", **{"from": "main"}, view="child")
    for _ in range(2):
        daemon.call("attach", view="child", cgroup=f"{one.cgroup}/")
    daemon.call("attach", view="child", cgroup=str(gone.cgroup))
    listed = {view["view"]: view["sandboxes"] for view in daemon.call("views")}
    assert listed == {"main": [], "child": [str(one.cgroup), str(gone.cgroup)]}
    gone.close()
    daemon.call("checkpoint", view="child")
    assert refused(lambda: daemon.call("discard", view="child")) == "SandboxAttached"
    daemon.call("detach", view="child", cgroup=str(one.cgroup))
    daemon.call("discard", view="child")


def test_paused_by_somebody_else_stays_paused(
    daemon: Daemon, sandbox: Callable[[str], Sandbox]
) -> None:
    daemon.call("create")
    paused = sandbox("paused")
    paused.run(["sleep", "60"], daemon.view())
    daemon.call("attach", view="main", cgroup=str(paused.cgroup))
    (paused.cgroup / "cgroup.freeze").write_text("1")
    daemon.call("checkpoint", view="main")
    assert paused.frozen


def test_sandbox_that_cannot_be_paused(
    daemon: Daemon, volume: Path, sandbox: Callable[[str], Sandbox]
) -> None:
    """A process that waits for a dead disk cannot freeze. The checkpoint fails and
    everything else goes on."""
    daemon.call("create", uid=AGENT, gid=AGENT)
    stuck, fine = sandbox("stuck"), sandbox("fine")
    image, disk = volume / "disk.img", volume / "disk"
    subprocess.run(["truncate", "-s", "200M", image], check=True)
    subprocess.run(["mkfs.btrfs", "-q", image], check=True)
    disk.mkdir()
    subprocess.run(["mount", "-o", "loop", image, disk], check=True)
    try:
        disk.chmod(0o777)
        subprocess.run(["fsfreeze", "-f", disk], check=True)
        blocked = stuck.run(["touch", disk / "file"], volume)
        while Path(f"/proc/{blocked.pid}/stat").read_text().rsplit(") ", 1)[1][0] != "D":
            time.sleep(0.01)
        writer = Writer(fine, daemon.view(), "w")
        for each in (fine, stuck):
            daemon.call("attach", view="main", cgroup=str(each.cgroup))
        assert refused(lambda: daemon.call("checkpoint", view="main")) == "FreezeTimeout"
        assert not fine.frozen and not stuck.frozen
        assert daemon.call("checkpoints", view="main") == []
        count = writer.finished
        time.sleep(0.1)
        assert writer.finished > count
    finally:
        subprocess.run(["fsfreeze", "-u", disk], check=True)
        blocked.wait(timeout=5)
        subprocess.run(["umount", disk], check=True)
    daemon.call("checkpoint", view="main")


# --- many agents and crashes ---


def change_files(rng: random.Random, folder: Path, tree: Tree) -> None:
    """Make a few random changes to a folder and to the copy of it in memory."""
    for _ in range(rng.randrange(1, 6)):
        files = [name for name in tree if not name.endswith("/")]
        match rng.randrange(4):
            case 0 if files:
                name = rng.choice(files)
                (folder / name).unlink()
                del tree[name]
            case 1 if files:
                old, new = rng.choice(files), f"moved-{rng.randrange(1000)}"
                (folder / old).rename(folder / new)
                tree[new] = tree.pop(old)
            case 2 if files:
                name, more = rng.choice(files), rng.randbytes(rng.randrange(5000))
                with (folder / name).open("ab") as handle:
                    handle.write(more)
                tree[name] += more
            case _:
                inside = rng.choice(["", "x/", "y/"])
                (folder / inside).mkdir(exist_ok=True)
                if inside:
                    tree[inside] = b""
                name = f"{inside}file-{rng.randrange(1000)}"
                tree[name] = rng.randbytes(rng.randrange(20_000))
                (folder / name).write_bytes(tree[name])


class Agent:
    """Works in views of its own and remembers what every checkpoint has to hold."""

    def __init__(self, daemon: Daemon, number: int, seed: int) -> None:
        self.daemon, self.name = daemon, f"agent-{number}"
        self.rng = random.Random(seed)
        self.saved: dict[str, Tree] = {}
        self.views: dict[str, Tree] = {}
        self.count = 0
        # A request without an answer may have been carried out or not
        self.unsure: str | None = None
        # The view of the latest discard
        self.leaving: str | None = None

    def _new_name(self) -> str:
        self.count += 1
        return f"{self.name}-{self.count}"

    def step(self) -> None:
        rng, call = self.rng, self.daemon.call
        if not self.views:
            name = self.unsure = self._new_name()
            call("branch", **{"from": "main"}, view=name)
            self.views[name] = {}
            return
        view = rng.choice(list(self.views))
        tree = self.views[view]
        change_files(rng, self.daemon.view(view), tree)
        action = rng.random()
        if action < 0.6:
            self.saved[call("checkpoint", view=view)["checkpoint"]] = dict(tree)
        elif action < 0.75:
            name = self.unsure = self._new_name()
            base = call("branch", **{"from": view}, view=name)["base"]
            self.saved[base] = dict(tree)
            self.views[name] = dict(tree)
        elif action < 0.9 and self.saved:
            checkpoint = rng.choice(list(self.saved))
            name = self.unsure = self._new_name()
            call("restore", checkpoint=checkpoint, view=name)
            self.views[name] = dict(self.saved[checkpoint])
        else:
            self.unsure = self.leaving = view
            del self.views[view]
            self.saved[call("discard", view=view)["checkpoint"]] = dict(tree)

    def verify(self) -> None:
        for checkpoint, tree in self.saved.items():
            assert read_tree(self.daemon.saved(checkpoint)) == tree, checkpoint
        for view, tree in self.views.items():
            assert read_tree(self.daemon.view(view)) == tree, view


@pytest.mark.parametrize("seed", range(3))
def test_many_agents_at_once(daemon: Daemon, seed: int) -> None:
    daemon.call("create")
    agents = [Agent(daemon, n, seed * 100 + n) for n in range(8)]

    def work(agent: Agent) -> None:
        for _ in range(40):
            agent.step()

    with ThreadPoolExecutor(8) as pool:
        list(pool.map(work, agents))
    for agent in agents:
        agent.verify()
    names = {view["view"] for view in daemon.call("views")}
    assert names == {"main"}.union(*(agent.views for agent in agents))


def test_same_name_at_once(daemon: Daemon) -> None:
    daemon.call("create")

    def attempt(number: int) -> str:
        try:
            daemon.call("branch", **{"from": "main"}, view=f"view-{number // 8}")
        except Refused as error:
            return str(error)
        return "ok"

    with ThreadPoolExecutor(8) as pool:
        results = list(pool.map(attempt, range(80)))
    assert results.count("ok") == 10 and results.count("AlreadyExists") == 70


def test_crash_before_a_checkpoint_has_its_number(daemon: Daemon) -> None:
    """The next start finishes it, because it is complete except for the build folders."""
    daemon.call("create", build=["target", "dist"])
    main = daemon.view()
    (main / "file").write_text("old")
    saved = daemon.saved(daemon.call("checkpoint", view="main")["checkpoint"])
    (main / "file").write_text("new")
    # A tool made one build folder anew, so a snapshot contains that one
    shutil.rmtree(main / "target")
    (main / "target/deep").mkdir(parents=True)
    (main / "target/deep/app").write_text("built")
    # XFS excludes build directories before the complete tree gets its temporary name.
    if XFS:
        daemon.call("checkpoint", view="main")
    daemon.stop(signal.SIGKILL)
    unfinished = saved.with_name(".new-2")
    if XFS:
        daemon.saved("main@2").rename(unfinished)
        (daemon.store / "workspaces/w/log/main/2").unlink(missing_ok=True)
    else:
        subprocess.run(["btrfs", "-q", "subvolume", "snapshot", "-r", main, unfinished], check=True)
    daemon.start()
    assert daemon.leftovers() == []
    expected = {"file": b"new"} if XFS else {"file": b"new", "dist/": b""}
    assert read_tree(daemon.saved("main@2")) == expected
    if not XFS:
        with pytest.raises(OSError, match="Read-only"):
            (daemon.saved("main@2") / "x").write_text("")
    changed = {"added": 0, "changed": 1, "moved": 0, "deleted": 0}
    assert daemon.call("log", view="main", last=1)[0]["files"] == changed


def test_killed_daemon(daemon: Daemon, sandbox: Callable[[str], Sandbox]) -> None:
    """Kill the daemon at random moments. What it acknowledged is there after a restart,
    nothing half-finished is, and no sandbox stays frozen."""
    daemon.call("create", build=["target"], uid=AGENT, gid=AGENT)
    busy = sandbox("busy")
    daemon.call("branch", **{"from": "main"}, view="shared")
    daemon.call("attach", view="shared", cgroup=str(busy.cgroup))
    writer = Writer(busy, daemon.view("shared"), "w")
    agents = [Agent(daemon, n, n) for n in range(6)]
    for agent in agents:
        agent.views = {}
    shared: list[tuple[str, int, int]] = []
    rng = random.Random(7)
    found_frozen = found_leftovers = 0

    def work(agent: Agent) -> None:
        try:
            while True:
                agent.unsure = None
                agent.step()
        except (ConnectionError, OSError):
            pass

    def save_shared() -> None:
        try:
            while True:
                before = writer.finished
                name = daemon.call("checkpoint", view="shared")["checkpoint"]
                shared.append((name, before, writer.finished))
        except (ConnectionError, OSError):
            pass

    for _ in range(40):
        with ThreadPoolExecutor(8) as pool:
            jobs = [pool.submit(work, agent) for agent in agents]
            jobs.append(pool.submit(save_shared))
            time.sleep(rng.uniform(0.02, 0.15))
            daemon.stop(signal.SIGKILL)
            for job in jobs:
                job.result()
        found_frozen += busy.frozen
        found_leftovers += bool(daemon.leftovers())
        daemon.start()
        assert not busy.frozen
        assert daemon.leftovers() == []
        existing = {view["view"] for view in daemon.call("views")}
        for agent in agents:
            # An interrupted branch or restore either happened or did not
            assert existing.issuperset(agent.views)
            if agent.unsure in existing and agent.unsure not in agent.views:
                daemon.call("discard", view=agent.unsure)

    for agent in agents:
        for tree in agent.views.values():
            tree.setdefault("target/", b"")
        if not XFS:
            # A Btrfs subvolume leaves an empty stub in every saved tree.
            for tree in agent.saved.values():
                tree.setdefault("target/", b"")
        agent.verify()
    for name, before, after in shared:
        writer.check(daemon.saved(name), before, after)
    # The kills did hit the moments this test is about
    assert shared and found_frozen > 0 and found_leftovers > 0


def test_stop_waits_for_running_requests(daemon: Daemon) -> None:
    daemon.call("create")
    agents = [Agent(daemon, n, n) for n in range(6)]

    def work(agent: Agent) -> None:
        try:
            while True:
                agent.unsure = None
                agent.step()
        except (ConnectionError, OSError):
            pass

    with ThreadPoolExecutor(6) as pool:
        jobs = [pool.submit(work, agent) for agent in agents]
        time.sleep(0.5)
        assert daemon.stop() == 0
        for job in jobs:
            job.result()
    assert daemon.leftovers() == []
    assert not daemon.socket.exists()
    daemon.start()
    # A request without an answer was not carried out
    existing = {view["view"] for view in daemon.call("views")}
    for agent in agents:
        if agent.unsure and agent.unsure not in agent.views:
            assert (agent.unsure in existing) == (agent.unsure == agent.leaving)
