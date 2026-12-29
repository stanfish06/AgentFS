"""What is left of a rebase or a merge after a crash, a power loss or on a full disk."""

import contextlib
import hashlib
import os
import random
import shutil
import signal
import subprocess
import threading
import time
from collections import Counter
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import pytest

from .daemon import AGENT, REAL_ROOT, XFS, Daemon, Disk, Refused, Sandbox, refused
from .repositories import commit, git
from .work import IMMUTABLE, File, lines, look, set_flag, write

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)


def files(folder: Path) -> dict[str, tuple[object, ...]]:
    """What is in a view, without its build folder and inode numbers."""
    found: dict[str, File] = look(folder)
    return {path: file[1:] for path, file in found.items() if "dist" not in path.split("/")}


class Story:
    """A branch with work of its own, and a parent that changes many files in every round."""

    request = "rebase"
    ends = ("as before", "done")
    # How often the daemon is killed
    rounds = 80
    # Whether every second kill waits until the daemon writes files
    is_aimed = False
    # How many files leave a full disk before each new try
    freed = 100

    def __init__(self, daemon: Daemon) -> None:
        self.daemon = daemon
        daemon.call("create", uid=AGENT, gid=AGENT, build=["web/dist"])
        self.main = daemon.view()
        write(self.main, {f"{folder}/{n}": "0" for folder in ("web", "docs") for n in range(40)})
        write(self.main, {"shared": lines()})
        self.child = daemon.branch("child")
        self.folder, self.round = "web", 0
        self.random = random.Random(3)
        # The files before and after the request
        self.before: Any = None
        self.after: Any = None

    def change_many(self, view: Path) -> str:
        """New content for all files, and another name for a folder."""
        self.round += 1
        text, old = f"round {self.round}", self.folder
        self.folder = {"web": "site", "site": "web"}[old]
        if (view / old / "dist").exists():
            shutil.rmtree(view / old / "dist")
        (view / old).rename(view / self.folder)
        for name in (self.folder, "docs"):
            for path in (view / name).iterdir():
                if path.is_file():
                    path.write_text(text)
        write(view, {f"docs/new {self.round}": text})
        (view / f"docs/new {self.round - 5}").unlink(missing_ok=True)
        return text

    def go_on(self) -> None:
        """Change files on both sides, and two of them in both."""
        text = self.change_many(self.main)
        write(self.main, {"both": text, "shared": lines(l3=text)})
        self.target = self.daemon.call("checkpoint", view="main")["checkpoint"]
        own = {"both": f"own {text}", "own": text}
        # It has what the last rebase took in
        old = (self.child / "shared").read_text().splitlines()[2]
        write(self.child, own | {"shared": lines(l3=old, l15=f"own {text}")})
        if (self.child / "web/dist").exists():
            (self.child / "web/dist/out").write_text("built")

        self.base = self.state()["base"]
        self.before = files(self.child)
        self.after = files(self.daemon.saved(self.target)) | {
            name: file for name, file in self.before.items() if name in own
        }
        merged = lines(l3=text, l15=f"own {text}").encode()
        kind, _, attributes = self.before["shared"]
        self.after["shared"] = (kind, hashlib.sha256(merged).hexdigest(), attributes)

    def state(self) -> dict[str, str]:
        return next(view for view in self.daemon.call("views") if view["view"] == "child")

    def is_half_written(self) -> bool:
        note = "trusted.agentfs.writing"
        histories = (self.daemon.store / "workspaces/w/checkpoints").iterdir()
        return any(
            note in os.listxattr(history) and os.getxattr(history, note) != b""
            for history in histories
        )

    def check(self) -> str:
        """The branch has its old files or the new ones, and the rest of its state fits them."""
        now, base = files(self.child), self.state()["base"]
        conflicts = [each["path"] for each in self.daemon.call("conflicts", view="child")]
        if base == self.base:
            assert now == self.before and conflicts == []
            return "as before"
        assert base == self.target and now == self.after and conflicts == ["both"]
        return "done"

    def finish(self) -> float:
        """Do the rebase if it did not happen. Returns how long it took."""
        start = time.monotonic()
        if self.check() == "as before":
            self.daemon.call("rebase", view="child")
        took = time.monotonic() - start
        assert self.check() == "done"
        self.daemon.call("resolve", view="child")
        return took


class MergeStory(Story):
    """A branch that changes many files in every round, and a parent that changes another."""

    request = "merge"
    ends = ("as before", "only in the parent", "done")

    def go_on(self) -> None:
        write(self.main, {"other": self.change_many(self.child)})
        if (self.main / "web/dist").exists():
            (self.main / "web/dist/out").write_text("built")
        self.base = self.state()["base"]
        self.before = files(self.main), files(self.child)
        self.after = self.before[1] | {"other": self.before[0]["other"]}

    def check(self) -> str:
        now, base = (files(self.main), files(self.child)), self.state()["base"]
        if base != self.base:
            assert now == (self.after, self.after) == (files(self.daemon.saved(base)), now[1])
            return "done"
        if now == self.before:
            return "as before"
        # The parent is written first and keeps the changes, whatever happens to the branch
        assert now == (self.after, self.before[1])
        return "only in the parent"

    def finish(self) -> float:
        start, state = time.monotonic(), self.check()
        if state == "as before":
            self.daemon.call("merge", view="child")
        took = time.monotonic() - start
        if state == "only in the parent":
            assert self.daemon.call("merge", view="child")["checkpoint"] is None
            assert self.daemon.call("rebase", view="child")["conflicts"] == []
        assert self.check() == "done"
        return took


class RepositoryStory(Story):
    """Both sides commit to a git repository in every round (D12)."""

    rounds = 40
    # Git takes most of the time, so kills at random moments hardly hit the rest
    is_aimed = True
    # btrfs takes seconds to look for space for each of the many files that git writes
    freed = 500

    def __init__(self, daemon: Daemon) -> None:
        self.daemon = daemon
        daemon.call("create", uid=AGENT, gid=AGENT)
        self.main = daemon.view()
        git(self.main, "init", "--quiet", "--initial-branch", "main")
        commit(self.main, "first", {"shared": lines()})
        self.child = daemon.branch("child")
        self.round = 0
        self.random = random.Random(3)

    def go_on(self) -> None:
        self.round += 1
        text = f"round {self.round}"
        old = (self.child / "shared").read_text().splitlines()
        many = {f"docs/{number}": text for number in range(100)}
        their = commit(self.main, text, many | {"shared": lines(l3=text)})
        self.target = self.daemon.call("checkpoint", view="main")["checkpoint"]
        # It has what the last rebase took in
        own = commit(self.child, text, {"own": text, "shared": lines(l3=old[2], l15=text)})
        self.commits = f"{own} {their}"
        self.base = self.state()["base"]
        self.before = files(self.child)

    def check(self) -> str:
        base = self.state()["base"]
        if base == self.base:
            assert files(self.child) == self.before
            return "as before"
        assert base == self.target and self.daemon.call("conflicts", view="child") == []
        assert git(self.child, "show", "--no-patch", "--format=%P") == self.commits
        assert git(self.child, "fsck", "--full", "--no-dangling", "--no-progress") == ""
        assert git(self.child, "status", "--porcelain") == ""
        return "done"

    def finish(self) -> float:
        start = time.monotonic()
        if self.check() == "as before":
            self.daemon.call("rebase", view="child")
        took = time.monotonic() - start
        assert self.check() == "done"
        return took


def attach_all(story: Story, sandbox: Callable[[str], Sandbox]) -> list[Sandbox]:
    """A sandbox for each of the two views."""
    boxes = []
    for name in ("main", "child"):
        box = sandbox(name)
        box.run(["sleep", "600"], story.daemon.view(name))
        story.daemon.call("attach", view=name, cgroup=str(box.cgroup))
        boxes.append(box)
    return boxes


each_kind = pytest.mark.parametrize("kind", [Story, MergeStory, RepositoryStory])


@each_kind
def test_killed_daemon(
    daemon: Daemon, sandbox: Callable[[str], Sandbox], kind: type[Story]
) -> None:
    """Kill the daemon at random moments, sometimes again while it starts."""
    story = kind(daemon)
    boxes = attach_all(story, sandbox)
    story.go_on()
    usual = story.finish()
    ends = Counter[str]()
    # Spread over the whole request and a little longer
    moments = [story.random.uniform(n, n + 1) / story.rounds * 1.3 for n in range(story.rounds)]
    story.random.shuffle(moments)
    for number, moment in enumerate(moments):
        story.go_on()
        with ThreadPoolExecutor(1) as pool:
            job = pool.submit(daemon.call, story.request, view="child")
            if story.is_aimed and number % 2:
                while not story.is_half_written() and not job.done():
                    pass
                time.sleep(story.random.uniform(0, 0.01))
            else:
                time.sleep(usual * moment)
            daemon.stop(signal.SIGKILL)
            ends["answered"] += job.exception() is None
        ends["half written"] += story.is_half_written()
        ends["paused"] += any(box.frozen for box in boxes)
        if story.random.random() < 0.5:
            daemon.launch()
            time.sleep(story.random.uniform(0, 0.03))
            daemon.stop(signal.SIGKILL)
        daemon.start()
        assert not any(box.frozen for box in boxes) and daemon.leftovers() == []
        end = story.check()
        assert end == "done" or job.exception() is not None
        ends[end] += 1
        usual = story.finish()
        assert daemon.leftovers() == []
    assert min(ends[each] for each in ("half written", "as before", "done", "answered")) > 0, ends


@each_kind
def test_power_loss(disk: Disk, kind: type[Story]) -> None:
    """What the disk has at any moment is the old state or the new one."""
    daemon = disk.daemon
    daemon.start()
    story = kind(daemon)
    daemon.call("branch", **{"from": "main"}, view="busy")
    ends = Counter[str]()
    for _ in range(3):
        story.go_on()
        # Files that no program waited for can be lost
        os.sync()
        copies, is_done = [], threading.Event()

        def save(is_done: threading.Event = is_done) -> None:
            """Every checkpoint of another view writes out what is there of the request."""
            while not is_done.is_set():
                daemon.call("checkpoint", view="busy")

        with ThreadPoolExecutor(2) as pool:
            others = pool.submit(save)
            job = pool.submit(daemon.call, story.request, view="child")
            try:
                while not job.done():
                    copies.append(disk.copy(f"copy-{len(copies)}"))
                copies.append(disk.copy(f"copy-{len(copies)}"))
            finally:
                is_done.set()
            others.result()
        assert daemon.stop() == 0
        disk.unmount()
        for copy in copies:
            copy.replace(disk.image)
            disk.mount()
            ends["half written"] += story.is_half_written()
            daemon.start()
            assert daemon.leftovers() == []
            end = story.check()
            ends[end] += 1
            assert daemon.stop() == 0
            disk.unmount()
        # The last one was made after the answer
        assert end == "done"
        disk.mount()
        daemon.start()
        story.finish()
    assert min(ends[each] for each in ("half written", *story.ends)) > 0, ends
    assert daemon.stop() == 0


class Filler:
    """Uses up the disk: the space for data once, and that for names as often as asked."""

    def __init__(self, folder: Path) -> None:
        self.folder, self.names = folder, list[Path]()
        folder.mkdir()
        with (folder / "big").open("wb", buffering=0) as big, contextlib.suppress(OSError):
            while big.write(bytes(4 << 20)):
                os.fsync(big.fileno())
        # Lists of changes need some
        os.truncate(folder / "big", (folder / "big").stat().st_size - (8 << 20))
        os.sync()

    def fill(self) -> None:
        with contextlib.suppress(OSError):
            while True:
                path = self.folder / f"name {len(self.names)}"
                path.touch()
                self.names.append(path)
                os.setxattr(path, "user.fill", os.urandom(3500))
        os.sync()

    def free(self, count: int) -> None:
        for _ in range(min(count, len(self.names))):
            self.names.pop().unlink()
        os.sync()


@each_kind
def test_full_disk(disk: Disk, sandbox: Callable[[str], Sandbox], kind: type[Story]) -> None:
    """Send a request again and again while the disk gets a little emptier."""
    daemon = disk.daemon
    daemon.start()
    story = kind(daemon)
    boxes = attach_all(story, sandbox)
    story.go_on()
    story.finish()
    story.go_on()
    filler = Filler(disk.mounted / "fill")
    filler.fill()
    failures = 0
    while filler.names:
        try:
            daemon.call(story.request, view="child")
            break
        except Refused as error:
            # Not `HalfWritten`: it has to notice before it changes a file
            assert str(error) == "NoSpace", error.message
            assert story.check() == "as before"
            assert not any(box.frozen for box in boxes) and daemon.leftovers() == []
            if not failures:
                # The way out of a full disk
                daemon.call("forget", checkpoint="main@1")
            failures += 1
        filler.free(story.freed)
    assert failures > 0 and story.check() != "as before"
    assert not any(box.frozen for box in boxes) and daemon.leftovers() == []
    filler.free(len(filler.names))
    story.finish()
    assert daemon.stop() == 0


@pytest.fixture
def halfway(daemon: Daemon, sandbox: Callable[[str], Sandbox]) -> tuple[Story, Sandbox, Path]:
    """A branch that has some of the new files and cannot go back, because nobody can replace
    the last one of them. Its sandbox is paused."""
    story = Story(daemon)
    box = sandbox("box")
    box.run(["sleep", "600"], story.child)
    daemon.call("attach", view="child", cgroup=str(box.cgroup))
    stuck = story.child / "docs/0"
    while not story.is_half_written():
        if story.round:
            daemon.start()
            story.finish()
        story.go_on()
        inode = stuck.stat().st_ino
        with ThreadPoolExecutor(1) as pool:
            job = pool.submit(daemon.call, "rebase", view="child")
            while stuck.stat().st_ino == inode and not job.done():
                pass
            daemon.stop(signal.SIGKILL)
    set_flag(stuck, IMMUTABLE)
    daemon.start()
    return story, box, stuck


def test_view_that_stays_half_written(halfway: tuple[Story, Sandbox, Path]) -> None:
    """Nobody works in it or with it until a request can bring its files back."""
    story, box, stuck = halfway
    daemon = story.daemon
    for request in (
        lambda: daemon.call("rebase", view="child"),
        lambda: daemon.call("merge", view="child"),
        lambda: daemon.call("checkpoint", view="child"),
        lambda: daemon.call("branch", **{"from": "child"}, view="deep"),
        lambda: daemon.call("attach", view="child", cgroup=str(box.cgroup)),
        lambda: daemon.call("diff", view="child"),
    ):
        assert refused(request) == "HalfWritten" and box.frozen
    assert "still half written" in daemon.log.read_text()
    daemon.log.write_text("")
    set_flag(stuck, 0)
    daemon.call("rebase", view="child")
    assert story.check() == "done" and not box.frozen and daemon.leftovers() == []


def test_discard_a_half_written_view(halfway: tuple[Story, Sandbox, Path]) -> None:
    story, box, _ = halfway
    daemon = story.daemon
    assert refused(lambda: daemon.call("discard", view="child", force=True)) == "SandboxAttached"
    box.kill()
    daemon.call("detach", view="child", cgroup=str(box.cgroup))
    assert refused(lambda: daemon.call("discard", view="child")) == "HalfWritten"
    last = daemon.call("discard", view="child", force=True)["checkpoint"]
    # What it was before the rebase is not lost
    assert files(daemon.saved(last)) == story.before
    assert not box.frozen and daemon.leftovers() == []
    # A new view of that name does not go back to it
    write(daemon.branch("child"), {"new": "x"})
    daemon.call("checkpoint", view="child")
    daemon.log.write_text("")
    daemon.stop(signal.SIGKILL)
    daemon.start()
    assert (daemon.view("child") / "new").read_text() == "x"


def test_checkpoints_that_get_their_numbers_later(daemon: Daemon) -> None:
    """The rebase itself is done. What it could not finish keeps the next request waiting."""
    daemon.call("create", build=["dist"])
    write(daemon.view(), {"a": "old"})
    child = daemon.branch("child")
    write(daemon.view(), {"a": "new"})
    daemon.call("checkpoint", view="main")
    # Ordinary build folders leave a checkpoint before it gets its number, but this one cannot
    (child / "dist").rmdir()
    write(child, {"dist/out": "built", "b": "own"})
    set_flag(child / "dist/out", IMMUTABLE)
    done = daemon.call("rebase", view="child")
    assert done["checkpoint"] == "child@2" and (child / "a").read_text() == "new"
    if XFS:
        # Exclusion during the walk never needs to unlink the immutable output.
        assert daemon.leftovers() == []
        assert daemon.call("diff", view="child")["start"] == "main@2"
    else:
        assert refused(lambda: daemon.call("diff", view="child")) == "NotPermitted"
        assert "have no numbers yet" in daemon.log.read_text()
        for unfinished in daemon.leftovers():
            command = ["btrfs", "property", "set", "-t", "subvol", unfinished, "ro", "false"]
            subprocess.run(command, check=True)
            set_flag(unfinished / "dist/out", 0)
    set_flag(child / "dist/out", 0)
    daemon.call("checkpoint", view="child")
    assert daemon.leftovers() == []
    saved = [each["checkpoint"] for each in daemon.call("checkpoints", view="child")]
    assert saved == ["child@1", "child@2", "child@3"]
    for each, text in zip(saved, ("old", "new", "new"), strict=True):
        assert look(daemon.saved(each)).keys() == {"a", "b"}
        assert (daemon.saved(each) / "a").read_text() == text
    compared = daemon.call("diff", view="child")
    assert compared["start"] == "main@2" and [each["path"] for each in compared["own"]] == ["b"]


def test_rules_cut_off(daemon: Daemon) -> None:
    """A workspace has its old rules or the new ones."""
    daemon.call("create")
    moments, start = random.Random(5), time.monotonic()
    old = daemon.call("rules", rules=[])
    usual = time.monotonic() - start
    ends = Counter[bool]()
    for number in range(40):
        new = [{"path": f"{number}", "run": ["true"], "seconds": 5}]
        with ThreadPoolExecutor(1) as pool:
            job = pool.submit(daemon.call, "rules", rules=new)
            time.sleep(moments.uniform(0, usual * 1.2))
            daemon.stop(signal.SIGKILL)
        daemon.start()
        assert daemon.leftovers() == []
        found = daemon.call("rules")
        assert found == new or (found == old and job.exception() is not None)
        ends[found == new] += 1
        old = found
    assert min(ends[True], ends[False]) > 0, ends
