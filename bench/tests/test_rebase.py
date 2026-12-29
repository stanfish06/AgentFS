"""Rebases, compared with what the files of both sides say."""

import os
import shutil
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pytest

from .daemon import (
    AGENT,
    REAL_ROOT,
    SUBVOLUME_ROOT,
    XFS,
    Daemon,
    Sandbox,
    check_build_folder,
    refused,
)
from .lists import check, entry, read_changes, shorten, summary
from .model import Family
from .work import IMMUTABLE, NO_CHECKSUMS, look, look_at, set_flag, write

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)


def reasons(conflicts: list[dict[str, Any]]) -> dict[str, list[str]]:
    return {conflict["path"]: conflict["reasons"] for conflict in conflicts}


def read(folder: Path) -> dict[str, str]:
    """The files of a view, without its build folders."""
    return {
        str(path.relative_to(folder)): path.read_text()
        for path in folder.rglob("*")
        if path.is_file() and not path.is_relative_to(folder / "target")
    }


def test_rebase(daemon: Daemon) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT, build=["target"])
    main = daemon.view()
    write(main, {"same": "1", "own": "1", "their": "1", "docs/a": "1", "docs/b": "1", "gone": "1"})
    child = daemon.branch("child")
    write(child, {"own": "2", "new": "child", "target/app": "built"})
    (child / "docs/a").rename(child / "a")
    write(main, {"their": "2", "docs/a": "2", "docs/c": "main"})
    (main / "gone").unlink()
    (main / "docs").rename(main / "text")
    (main / "their").chmod(0o700)
    os.chown(main / "their", AGENT, AGENT)
    os.setxattr(main / "their", "user.note", b"x")
    # Only what the parent has saved comes along
    daemon.call("checkpoint", view="main")
    write(main, {"later": "1"})

    old = time.time() - 1000
    for name in ("same", "a", "target/app"):
        os.utime(child / name, (old, old))
    before = read(child)
    answer = daemon.call("rebase", view="child", by="agent 7")
    assert read(child) == {
        "same": "1",
        "own": "2",
        "new": "child",
        "their": "2",
        "a": "2",
        "text/b": "1",
        "text/c": "main",
    }
    assert look_at(child / "their")[1:] == look_at(main / "their")[1:]
    # Tools that compare times see the new content, and nothing else looks new
    assert (child / "a").stat().st_mtime > old + 900
    assert (child / "same").stat().st_mtime == (child / "target/app").stat().st_mtime == old
    assert (child / "target/app").read_text() == "built"

    assert answer.pop("paused_us") == 0
    assert answer == {
        "base": "main@2",
        "checkpoint": "child@2",
        "files": {"added": 1, "changed": 2, "moved": 1, "deleted": 1},
        "merged": [],
        "conflicts": [],
    }
    views = {view["view"]: view for view in daemon.call("views")}
    assert views["child"]["base"] == "main@2" and views["child"]["conflicts"] == 0

    # Saved before and after, so nothing the agent did can get lost
    log = daemon.call("log", view="child")
    assert [(each["checkpoint"], each["op"], each["with"], each["from"]) for each in log] == [
        ("child@1", "checkpoint", None, "main@1"),
        ("child@2", "rebase", "main@2", "child@1"),
    ]
    assert {each["by"] for each in log} == {"agent 7"}
    assert read(daemon.saved("child@1")) == before
    assert read(daemon.saved("child@2")) == read(child)
    assert summary(daemon, "child@2") == {
        "a": "changed",
        "gone": "deleted",
        "text": "moved from docs",
        "text/c": "added",
        "their": "changed",
    }
    # The branch still differs from its parent in what it did itself
    found = daemon.call("diff", view="child", **{"with": "main@2"})
    assert found["start"] == "main@2" and found["their"] == []
    assert shorten(read_changes(found["own"])) == {
        "a": "moved from text/a",
        "new": "added",
        "own": "changed",
    }
    # Nothing new to take in
    answer = daemon.call("rebase", view="child")
    assert answer["base"] == "main@2" and answer["checkpoint"] is None
    assert len(daemon.call("checkpoints", view="child")) == 2


def test_conflicts(daemon: Daemon) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT)
    main = daemon.view()
    names = ("content", "mode", "moved", "gone here", "gone there", "agreed")
    write(main, {name: "old" for name in names})
    child = daemon.branch("child")
    for view, text in ((main, "main"), (child, "child")):
        write(view, {"content": text, "taken": text, "agreed": "both"})
        (view / "moved").rename(view / f"moved by {text}")
    (main / "mode").chmod(0o600)
    (child / "mode").chmod(0o755)
    write(main, {"gone here": "main"})
    (child / "gone here").unlink()
    write(child, {"gone there": "child"})
    (main / "gone there").unlink()
    (main / "folder").mkdir()
    write(main, {"folder/inside": "main"})
    write(child, {"folder": "a file"})
    daemon.call("checkpoint", view="main")

    before = look(child)
    answer = daemon.call("rebase", view="child")
    # The branch keeps its own version of each
    assert look(child) == before
    assert reasons(answer["conflicts"]) == {
        "content": ["content"],
        "folder": ["name_taken"],
        "gone here": ["deleted_by_own"],
        "gone there": ["deleted_by_their"],
        "mode": ["attributes"],
        "moved by child": ["moved"],
        "taken": ["content"],
    }
    conflicts = {conflict["path"]: conflict for conflict in answer["conflicts"]}
    assert daemon.call("conflicts", view="child") == answer["conflicts"]
    paths = [conflicts["moved by child"][side] for side in ("base", "own", "their")]
    assert paths == ["moved", "moved by child", "moved by main"]
    own = daemon.call("checkpoints", view="child")[0]["checkpoint"]
    for path, states in {
        "content": {"base": "main@1", "own": own, "their": "main@2"},
        "taken": {"own": own, "their": "main@2"},
        "gone here": {"base": "main@1", "their": "main@2"},
        "gone there": {"base": "main@1", "own": own},
        "mode": {"base": "main@1", "own": own, "their": "main@2"},
    }.items():
        folder = Path(conflicts[path]["folder"])
        assert (folder.stat().st_uid, folder.stat().st_gid) == (AGENT, AGENT)
        made = {"merged"} if conflicts[path]["merged"] else set()
        assert made == ({"merged"} if path == "content" else set())
        assert {version.name for version in folder.iterdir()} == states.keys() | made
        for side, state in states.items():
            assert look_at(folder / side)[1:] == look_at(daemon.saved(state) / path)[1:]
    assert conflicts["folder"]["kind"] == "folder"
    assert conflicts["folder"]["their"] == "folder" and conflicts["folder"]["own"] is None

    def count() -> int:
        return next(view["conflicts"] for view in daemon.call("views") if view["view"] == "child")

    # Another rebase has to wait for the answers
    assert count() == 7
    assert refused(lambda: daemon.call("rebase", view="child")) == "OpenConflicts"
    assert refused(lambda: daemon.call("resolve", view="child", path="none")) == "UnknownConflict"
    write(child, {"content": "main and child"})
    assert daemon.call("resolve", view="child", path="content") == {"conflicts": 6}
    assert (
        refused(lambda: daemon.call("resolve", view="child", path="content")) == "UnknownConflict"
    )
    assert count() == 6
    daemon.stop()
    daemon.start()
    assert count() == 6
    assert daemon.call("resolve", view="child") == {"conflicts": 0}
    assert daemon.call("conflicts", view="child") == []

    # What was decided once does not come up again
    write(main, {"other": "main"})
    daemon.call("checkpoint", view="main")
    answer = daemon.call("rebase", view="child")
    assert answer["conflicts"] == [] and answer["files"]["added"] == 1
    assert (child / "content").read_text() == "main and child"
    assert not (child / "gone here").exists() and (child / "gone there").exists()
    daemon.call("discard", view="child")
    assert not list((daemon.store / "workspaces/w/conflicts").iterdir())


def test_replaced_links(daemon: Daemon) -> None:
    """A link gets a new target by making a new one. Git also makes a new one with the old
    target, when it brings back a commit."""
    daemon.call("create")
    main = daemon.view()

    def point(view: Path, target: str, *names: str) -> None:
        for name in names:
            (view / name).unlink(missing_ok=True)
            (view / name).symlink_to(target)

    names = ("both", "gone", "own", "same", "their")
    point(main, "old", *names)
    child = daemon.branch("child")
    point(main, "old", "gone", "own", "same")
    point(main, "main", "both", "their")
    point(child, "child", "both", "own")
    (child / "gone").unlink()
    daemon.call("checkpoint", view="main")
    assert summary(daemon, "main@2") == dict.fromkeys(names, "changed")
    conflicts = daemon.call("rebase", view="child")["conflicts"]
    assert reasons(conflicts) == {"both": ["content"]}
    versions = {each.name: str(each.readlink()) for each in Path(conflicts[0]["folder"]).iterdir()}
    assert versions == {"base": "old", "own": "child", "their": "main"}
    links = {each.name: str(each.readlink()) for each in child.iterdir()}
    assert links == {"both": "child", "own": "child", "same": "old", "their": "main"}


def test_moved_folders(daemon: Daemon) -> None:
    """Folders that move, go or change places take along what only the branch has in them."""
    daemon.call("create", build=["web/dist", "app/target", "old/target"])
    main = daemon.view()
    write(main, {"web/page": "1", "app/main": "1", "old/main": "1", "a/1": "a", "b/2": "b"})
    daemon.call("checkpoint", view="main")
    child = daemon.branch("child")
    for name in ("web/dist", "app/target", "old/target"):
        check_build_folder(child / name)
        write(child, {f"{name}/out": "built"})
    write(child, {"web/own": "child", "a/own": "child"})
    for name in ("page", "own"):
        os.utime(child / "web" / name, (1000, 1000))
    os.utime(child / "a/own", (1000, 1000))
    # "web" moves and "old" goes, each with a build folder. "a" and "b" change places.
    (main / "web/dist").rmdir()
    (main / "web").rename(main / "site")
    shutil.rmtree(main / "old")
    (main / "a").rename(main / "between")
    (main / "b").rename(main / "a")
    (main / "between").rename(main / "b")
    daemon.call("checkpoint", view="main")

    answer = daemon.call("rebase", view="child")
    assert answer["conflicts"] == []
    assert read(child) == {
        "site/page": "1",
        "site/own": "child",
        "app/main": "1",
        "app/target/out": "built",
        "a/2": "b",
        "b/1": "a",
        "b/own": "child",
    }
    # The path "site" was not used before. "b" was, and could look built already.
    assert (child / "site/own").stat().st_mtime == 1000
    assert (child / "b/own").stat().st_mtime > 1000
    # The build folder of "web" does not fit any more and is made again where it belongs
    assert not (child / "site/dist").exists()
    write(child, {"web/page": "2"})
    daemon.call("checkpoint", view="child")
    check_build_folder(child / "web/dist")


def test_ordinary_build_folder(daemon: Daemon) -> None:
    """Some tools delete the build folder and make an ordinary one."""
    daemon.call("create", build=["app/target"])
    main = daemon.view()
    write(main, {"app/main": "1", "other": "1"})
    child = daemon.branch("child")
    (child / "app/target").rmdir()
    write(child, {"app/target/out": "built"})
    if not XFS:
        assert (child / "app/target").stat().st_ino != SUBVOLUME_ROOT
    write(main, {"other": "2"})
    daemon.call("checkpoint", view="main")
    daemon.call("rebase", view="child")
    assert read(child) == {"app/main": "1", "app/target/out": "built", "other": "2"}
    for checkpoint in ("child@1", "child@2"):
        assert not (daemon.saved(checkpoint) / "app/target").exists()
    # Now the parent moves the folder it is in
    (main / "app/target").rmdir()
    (main / "app").rename(main / "program")
    daemon.call("checkpoint", view="main")
    daemon.call("rebase", view="child")
    assert read(child) == {"program/main": "1", "other": "2"}


def test_parent_that_is_gone(daemon: Daemon) -> None:
    daemon.call("create")
    main = daemon.view()
    write(main, {"main": "1"})
    parent = daemon.branch("parent")
    write(parent, {"parent": "1"})
    child = daemon.branch("child", "parent")
    write(child, {"child": "1"})
    write(parent, {"parent": "2"})
    write(main, {"main": "2"})
    daemon.call("checkpoint", view="main")
    # Its last checkpoint has what the branch has not seen yet
    daemon.call("discard", view="parent")
    answer = daemon.call("rebase", view="child")
    assert answer["base"] == "main@2" and answer["conflicts"] == []
    assert answer["files"] == {"added": 0, "changed": 2, "moved": 0, "deleted": 0}
    assert read(child) == {"main": "2", "parent": "2", "child": "1"}
    assert [each["with"] for each in daemon.call("log", view="child")] == [
        None,
        "parent@2",
        None,
        "main@2",
    ]
    # What the parent did is now the branch's own work
    found = daemon.call("diff", view="child", **{"with": "main@2"})
    assert shorten(read_changes(found["own"])) == {"child": "added", "parent": "added"}

    # A new view with the name of the old parent has nothing to do with the branch
    parent = daemon.branch("parent")
    child = daemon.branch("child2", "parent")
    write(parent, {"parent": "3"})
    daemon.call("discard", view="parent")
    parent = daemon.branch("parent")
    write(parent, {"unrelated": "1"})
    daemon.call("checkpoint", view="parent")
    write(main, {"main": "3"})
    daemon.call("checkpoint", view="main")
    answer = daemon.call("rebase", view="child2")
    assert answer["base"].startswith("main@")
    assert read(child) == {"main": "3", "parent": "3"}


def test_new_parent(daemon: Daemon) -> None:
    daemon.call("create")
    main = daemon.view()
    write(main, {"file": "1"})
    one, two = daemon.branch("one"), daemon.branch("two")
    write(one, {"one": "1"})
    write(two, {"two": "1", "file": "2"})
    daemon.call("checkpoint", view="two")
    answer = daemon.call("rebase", view="one", onto="two")
    assert answer["base"] == "two@1"
    assert read(one) == {"file": "2", "one": "1", "two": "1"}
    # From now on it follows the new parent
    write(two, {"two": "2"})
    daemon.call("checkpoint", view="two")
    assert daemon.call("rebase", view="one")["base"] == "two@2"
    assert (one / "two").read_text() == "2"

    for fields, error in (
        ({"view": "main"}, "NoParent"),
        ({"view": "main", "onto": "two"}, "NoParent"),
        ({"view": "two", "onto": "one"}, "InvalidParent"),
        ({"view": "two", "onto": "two"}, "InvalidParent"),
        ({"view": "two", "onto": "none"}, "UnknownView"),
        ({"view": "none"}, "UnknownView"),
        ({"view": "../x"}, "InvalidName"),
    ):
        assert refused(lambda f=fields: daemon.call("rebase", **f)) == error


def test_checkpoints_that_a_rebase_needs(daemon: Daemon) -> None:
    daemon.call("create")
    main = daemon.view()
    write(main, {"file": "1"})
    child = daemon.branch("child")
    write(child, {"own": "1"})
    write(main, {"file": "2"})
    daemon.call("checkpoint", view="main")
    daemon.call("rebase", view="child")
    write(child, {"own": "2"})
    daemon.call("checkpoint", view="child")
    for checkpoint in ("main@2", "child@2"):
        assert (
            refused(lambda c=checkpoint: daemon.call("forget", checkpoint=c)) == "CheckpointInUse"
        )
    # The branch does not go back to the first one any more
    for checkpoint in ("main@1", "child@1", "child@3"):
        daemon.call("forget", checkpoint=checkpoint)
    write(main, {"file": "3"})
    daemon.call("checkpoint", view="main")
    deep = daemon.branch("deep", "child")
    answer = daemon.call("rebase", view="child")
    assert read(child) == {"file": "3", "own": "2"} and answer["conflicts"] == []
    # A branch of a rebased branch, and a view restored from before it
    write(deep, {"deep": "1"})
    assert daemon.call("rebase", view="deep")["base"] == "child@6"
    assert read(deep) == {"deep": "1", "file": "3", "own": "2"}
    daemon.call("restore", checkpoint="child@4", view="back")
    assert read(daemon.view("back")) == {"file": "2", "own": "2"}
    assert daemon.call("rebase", view="back")["base"] == "child@6"
    assert read(daemon.view("back")) == {"file": "3", "own": "2"}


def test_open_files(daemon: Daemon, sandbox: Callable[[str], Sandbox]) -> None:
    """A program that has a file open keeps the old one, and the sandbox runs on."""
    daemon.call("create", uid=AGENT, gid=AGENT)
    main = daemon.view()
    write(main, {"file": "old"})
    child = daemon.branch("child")
    box = sandbox("box")
    daemon.call("attach", view="child", cgroup=str(box.cgroup))
    reader = box.run(
        ["sh", "-c", "exec 3<file; while [ ! -e stop ]; do sleep 0.01; done; cat <&3 >out"], child
    )
    # Before the shell starts, its process has the files that the test has open
    while Path(f"/proc/{reader.pid}/fd/3").resolve() != child / "file":
        time.sleep(0.01)
    write(main, {"file": "new", "stop": ""})
    daemon.call("checkpoint", view="main")
    answer = daemon.call("rebase", view="child")
    assert answer["paused_us"] > 0 and not box.frozen
    assert reader.wait(timeout=10) == 0
    assert (child / "out").read_text() == "old" and (child / "file").read_text() == "new"


@pytest.mark.skipif(XFS, reason="requires the Btrfs no-checksum inode flag")
def test_file_without_checksums(daemon: Daemon) -> None:
    """btrfs cannot share the data of such a file with an ordinary one."""
    daemon.call("create")
    main = daemon.view()
    for name in ("disk", "plain"):
        (main / name).touch()
    set_flag(main / "disk", NO_CHECKSUMS)
    write(main, {"disk": "1" * 100_000, "plain": "1" * 100_000})
    child = daemon.branch("child")
    write(main, {"disk": "2" * 300_000, "plain": "2" * 300_000})
    daemon.call("checkpoint", view="main")
    daemon.call("rebase", view="child")
    assert read(child) == read(main)


def test_rebase_that_fails(daemon: Daemon) -> None:
    """Whatever stops it in the middle, the view and its history are as before."""
    daemon.call("create", build=["web/dist"])
    main = daemon.view()
    write(main, {f"file{number}": "1" for number in range(20)} | {"web/page": "1"})
    child = daemon.branch("child")
    write(child, {"own": "1", "web/dist/out": "built", "file3": "own"})
    write(main, {f"file{number}": "2" for number in range(20)} | {"new": "1"})
    (main / "web/dist").rmdir()
    (main / "web").rename(main / "site")
    daemon.call("checkpoint", view="main")
    # Not even root can replace this file
    set_flag(child / "file12", IMMUTABLE)
    before = {path: file for path, file in look(child).items() if not path.startswith("web/dist/")}
    assert refused(lambda: daemon.call("rebase", view="child")) == "NotPermitted"
    after = look(child)
    # Files that were replaced and put back are new ones with the old content
    assert {path: file[1:] for path, file in after.items()} == {
        path: file[1:] for path, file in before.items()
    }
    check_build_folder(child / "web/dist")
    assert daemon.call("checkpoints", view="child") == []
    assert (
        next(view for view in daemon.call("views") if view["view"] == "child")["base"] == "main@1"
    )
    set_flag(child / "file12", 0)
    answer = daemon.call("rebase", view="child")
    assert reasons(answer["conflicts"]) == {"file3": ["content"]}
    assert (child / "file12").read_text() == "2" and (child / "site/page").exists()


def test_lists_of_a_rebase(daemon: Daemon) -> None:
    """A file that the branch moved and the parent changed is still the same file."""
    daemon.call("create")
    main = daemon.view()
    write(main, {"a": "1", "docs/b": "1"})
    child = daemon.branch("child")
    (child / "a").rename(child / "moved")
    write(main, {"a": "2"})
    (main / "docs/b").rename(main / "b")
    write(main, {"b": "2"})
    daemon.call("checkpoint", view="main")
    daemon.call("rebase", view="child")
    assert summary(daemon, "child@2") == {"b": "moved from docs/b", "moved": "changed"}
    states = [look(daemon.saved(f"child@{number}")) for number in (1, 2)]
    check(states[0], states[1], entry(daemon, "child@2")[1])


@pytest.mark.parametrize("seed", range(6))
def test_random_rebases(daemon: Daemon, seed: int) -> None:
    family = Family(daemon, seed)
    choose = family.random
    family.workers["main"].work(50)
    for name in ("one", "two"):
        family.branch("main", name)
    family.workers["one"].work(5)
    family.branch("one", "deep")
    for _ in range(12):
        for view, worker in family.workers.items():
            worker.work(choose.choice([0, 2, 8]))
            if choose.random() < 0.8:
                family.save(view)
        view = choose.choice(["one", "two", "deep"])
        onto = choose.choice([None, None, None, "main", "one", "two"])
        family.rebase(view, onto if onto and family.has_saved(onto) else None)
    assert family.seen["without conflicts"] + family.seen["with conflicts"] > 0, family.seen
