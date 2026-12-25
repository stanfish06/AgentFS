"""What the daemon says about changes, compared with the files themselves."""

import json
import os
import shutil
from pathlib import PurePosixPath
from typing import Any

import pytest

from .daemon import AGENT, REAL_ROOT, Daemon, refused
from .work import Tree, Worker, look

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)

Change = dict[str, Any]


def read_path(value: str | list[int]) -> str:
    """A path comes as a list of bytes when it is not UTF-8."""
    return value if isinstance(value, str) else os.fsdecode(bytes(value))


def entry(daemon: Daemon, checkpoint: str) -> tuple[dict[str, Any], list[Change]]:
    """The facts and the changes that the log holds about a checkpoint."""
    view, number = checkpoint.split("@")
    # The list is made after the answer to the checkpoint, and this waits for it
    daemon.call("log", view=view, last=1)
    text = (daemon.store / "workspaces/w/log" / view / number).read_text()
    header, *changes = [json.loads(line) for line in text.splitlines()]
    for change in changes:
        change["path"] = read_path(change["path"])
        change["was"] = read_path(change.get("was", change["path"]))
    return header, changes


def summary(daemon: Daemon, checkpoint: str) -> dict[str, str]:
    """What happened to each path, in short."""
    shown = {}
    for change in entry(daemon, checkpoint)[1]:
        text = change["change"]
        if change["was"] != change["path"]:
            text += f" from {change['was']}"
        shown[change["path"]] = text
    return shown


def check(old: Tree, new: Tree, changes: list[Change]) -> None:
    """The changes turn `old` into `new`, and name nothing that stayed the same."""
    gone = {change["path"] for change in changes if change["change"] == "deleted"}
    added = {change["path"] for change in changes if change["change"] == "added"}
    kept = {change["was"]: change for change in changes if change["change"] in ("moved", "changed")}
    assert len(gone) + len(added) + len(kept) == len(changes), "a path is named twice"

    def now(path: str) -> str:
        """Where a path of the old state is. A folder takes along what is in it."""
        if path == ".":
            return path
        if path in kept:
            return kept[path]["path"]
        assert path not in gone, "something is in a deleted folder and not named"
        above = PurePosixPath(path)
        return str(PurePosixPath(now(str(above.parent))) / above.name)

    places = {path: now(path) for path in old if path not in gone}
    assert sorted([*places.values(), *added]) == sorted(new)
    for path, place in places.items():
        before, after, change = old[path], new[place], kept.get(path)
        assert before.kind == after.kind
        if not (change and change["content"]):
            assert before.content == after.content, f"new content of {place} is not named"
        if not (change and change["attributes"]):
            assert before.attributes == after.attributes, f"new attributes of {place} are not named"
    for change in changes:
        place = change["path"]
        assert change["kind"] == (old if change["change"] == "deleted" else new)[place].kind
    # A file with one name that is still there was moved, not deleted and added
    single = {file.inode for file in old.values()} & {file.inode for file in new.values()}
    names = [file.inode for file in [*old.values(), *new.values()]]
    for path, file in old.items():
        if file.inode in single and names.count(file.inode) == 2:
            assert new[places[path]].inode == file.inode, f"{path} was moved"


@pytest.mark.parametrize("seed", range(12))
def test_random_work(daemon: Daemon, seed: int) -> None:
    daemon.call("create")
    worker = Worker(daemon.view(), seed)
    worker.work(40)
    before = daemon.call("checkpoint", view="main")["checkpoint"]
    for _ in range(25):
        worker.work(worker.random.choice([1, 3, 12]))
        after = daemon.call("checkpoint", view="main")["checkpoint"]
        logged = daemon.call("log", view="main", last=1)[0]
        header, changes = entry(daemon, after)
        assert logged["from"] == header["from"] == before
        assert sum(logged["files"].values()) == len(changes)
        check(look(daemon.saved(before)), look(daemon.saved(after)), changes)
        before = after


def test_log(daemon: Daemon) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT)
    main = daemon.view()
    (main / "a").write_text("one")
    daemon.call("checkpoint", view="main", by="anna", note="first")
    daemon.call("branch", **{"from": "main"}, view="child", by="planner")
    child = daemon.view("child")
    (child / "a").write_text("two")
    (child / "docs").mkdir()
    daemon.call("checkpoint", view="child", by="agent 7")
    (child / "a").rename(child / "docs/b")
    daemon.call("checkpoint", view="child", by="agent 8", note="moved")

    def told(view: str, *fields: str, last: int | None = None) -> list[tuple[Any, ...]]:
        log = daemon.call("log", view=view, last=last)
        return [tuple(each[field] for field in fields) for each in log]

    # Nobody knows what was there before the first one
    assert told("main", "checkpoint", "from", "op", "by", "note", "files") == [
        ("main@1", None, "checkpoint", "anna", "first", None),
        (
            "main@2",
            "main@1",
            "branch",
            "planner",
            "branch child",
            {"added": 0, "changed": 0, "moved": 0, "deleted": 0},
        ),
    ]
    # A branch goes on from the checkpoint of its parent
    assert told("child", "checkpoint", "from", "by") == [
        ("child@1", "main@2", "agent 7"),
        ("child@2", "child@1", "agent 8"),
    ]
    assert summary(daemon, "child@1") == {"a": "changed", "docs": "added"}
    assert summary(daemon, "child@2") == {"docs/b": "moved from a"}
    assert told("child", "checkpoint", last=1) == [("child@2",)]
    assert refused(lambda: daemon.call("log", view="none")) == "UnknownView"
    assert refused(lambda: daemon.call("checkpoint", view="child", by="x" * 300)) == "NoteTooLong"


def test_log_outlives_checkpoints_and_views(daemon: Daemon) -> None:
    daemon.call("create")
    daemon.call("branch", **{"from": "main"}, view="child")
    child = daemon.view("child")
    for number in range(3):
        (child / f"f{number}").write_text("x")
        daemon.call("checkpoint", view="child")
    # What a power loss can leave of an entry. It is made again before it is needed for good.
    assert entry(daemon, "child@2")[1]
    for number, size in {"1": 0, "2": 150, "3": 0}.items():
        os.truncate(daemon.store / "workspaces/w/log/child" / number, size)
    daemon.call("forget", checkpoint="child@2")
    (child / "f3").write_text("x")
    daemon.call("discard", view="child", by="anna")
    # The parent's checkpoint is free now, and the branch's list was made from it. But the
    # parent needs one to go on from.
    assert refused(lambda: daemon.call("forget", checkpoint="main@1")) == "CheckpointInUse"
    daemon.call("checkpoint", view="main")
    daemon.call("forget", checkpoint="main@1")
    log = daemon.call("log", view="child")
    assert [(each["checkpoint"], each["from"], each["forgotten"]) for each in log] == [
        ("child@1", "main@1", False),
        ("child@2", "child@1", True),
        ("child@3", "child@2", False),
        ("child@4", "child@3", False),
    ]
    assert [each["files"]["added"] for each in log] == [1, 1, 1, 1]
    assert log[-1]["op"] == "discard" and log[-1]["by"] == "anna"

    # A new view of the same name goes on from its own parent
    (daemon.view() / "other").write_text("x")
    daemon.call("branch", **{"from": "main"}, view="child")
    daemon.call("checkpoint", view="child")
    assert daemon.call("log", view="child", last=1)[0]["from"] == "main@3"
    assert summary(daemon, "child@5") == {}


def test_state_before_a_forgotten_checkpoint(daemon: Daemon) -> None:
    """After the newest checkpoint is gone, the next list starts from an older state."""
    daemon.call("create")
    main = daemon.view()
    for name in "abc":
        (main / name).write_text("x")
        daemon.call("checkpoint", view="main")
    daemon.call("forget", checkpoint="main@3")
    (main / "d").write_text("x")
    daemon.call("checkpoint", view="main")
    assert daemon.call("log", view="main", last=1)[0]["from"] == "main@2"
    assert summary(daemon, "main@4") == {"c": "added", "d": "added"}


def test_file_with_two_names(daemon: Daemon) -> None:
    daemon.call("create")
    main = daemon.view()
    for name in ("one", "two"):
        (main / name).mkdir()
    (main / "one/a").write_text("x")
    (main / "two/b").hardlink_to(main / "one/a")
    daemon.call("checkpoint", view="main")
    # Writing through one name changes the file behind the other as well
    (main / "one/a").write_text("y")
    daemon.call("checkpoint", view="main")
    assert summary(daemon, "main@2") == {"one/a": "changed", "two/b": "changed"}
    (main / "one/a").unlink()
    (main / "c").hardlink_to(main / "two/b")
    daemon.call("checkpoint", view="main")
    assert summary(daemon, "main@3") == {"c": "moved from one/a"}


def test_build_folders_are_not_listed(daemon: Daemon) -> None:
    daemon.call("create", build=["target", "web/node_modules"])
    main = daemon.view()
    (main / "target/app").write_text("built")
    (main / "web").mkdir()
    (main / "web/page").write_text("x")
    daemon.call("checkpoint", view="main")
    assert (main / "web/node_modules").stat().st_ino == 256
    (main / "web/node_modules/pkg").write_text("x")
    # A tool puts an ordinary folder in the place of the subvolume
    shutil.rmtree(main / "target", ignore_errors=True)
    (main / "target").mkdir(exist_ok=True)
    (main / "target/app").write_text("built again")
    (main / "web/page").write_text("y")
    daemon.call("branch", **{"from": "main"}, view="child")
    assert summary(daemon, "main@2") == {"web/page": "changed"}
    # The deleted folder holds a build folder, which btrfs cannot name
    child = daemon.view("child")
    shutil.rmtree(child / "web")
    (child / "page").write_text("x")
    daemon.call("checkpoint", view="child")
    assert summary(daemon, "child@1") == {"web": "deleted", "web/page": "deleted", "page": "added"}


def test_view_from_before_there_was_a_log(daemon: Daemon) -> None:
    """Bring a workspace into the state that an older daemon left."""
    daemon.call("create")
    daemon.call("checkpoint", view="main")
    daemon.call("branch", **{"from": "main"}, view="child")
    # Wait until the lists are made
    daemon.call("log", view="main")
    folder = daemon.store / "workspaces/w"
    shutil.rmtree(folder / "log")
    os.setxattr(folder / "views/main", "trusted.agentfs.view", b'{"base":null}')
    os.setxattr(folder / "views/child", "trusted.agentfs.view", b'{"base":"main@2"}')
    for view in ("main", "child"):
        (daemon.view(view) / "new").write_text("x")
        daemon.call("checkpoint", view=view)
        (daemon.view(view) / "newer").write_text("x")
        daemon.call("checkpoint", view=view)
    assert [each["from"] for each in daemon.call("log", view="main")] == [
        None,
        "main@1",
        "main@2",
        "main@3",
    ]
    assert [each["from"] for each in daemon.call("log", view="child")] == ["main@2", "child@1"]
    assert summary(daemon, "main@4") == summary(daemon, "child@2") == {"newer": "added"}
    assert summary(daemon, "child@1") == {"new": "added"}
