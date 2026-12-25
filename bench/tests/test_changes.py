"""What the daemon says about changes, compared with the files themselves."""

import contextlib
import json
import os
import shutil
from pathlib import PurePosixPath
from typing import Any

import pytest

from .daemon import AGENT, REAL_ROOT, Daemon, Refused, refused
from .work import Tree, Worker, look

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)

Change = dict[str, Any]


def read_path(value: str | list[int]) -> str:
    """A path comes as a list of bytes when it is not UTF-8."""
    return value if isinstance(value, str) else os.fsdecode(bytes(value))


def read_changes(changes: list[Change]) -> list[Change]:
    for change in changes:
        change["path"] = read_path(change["path"])
        change["was"] = read_path(change.get("was") or change["path"])
    return changes


def entry(daemon: Daemon, checkpoint: str) -> tuple[dict[str, Any], list[Change]]:
    """The facts and the changes that the log holds about a checkpoint."""
    view, number = checkpoint.split("@")
    # The list is made after the answer to the checkpoint, and this waits for it
    daemon.call("log", view=view, last=1)
    text = (daemon.store / "workspaces/w/log" / view / number).read_text()
    header, *changes = [json.loads(line) for line in text.splitlines()]
    return header, read_changes(changes)


def summary(daemon: Daemon, checkpoint: str) -> dict[str, str]:
    """What a checkpoint did to each path, in short."""
    return shorten(entry(daemon, checkpoint)[1])


def shorten(changes: list[Change]) -> dict[str, str]:
    shown = {}
    for change in changes:
        text = change["change"]
        if change["was"] != change["path"]:
            text += f" from {change['was']}"
        shown[change["path"]] = text
    return shown


def check(
    old: Tree, new: Tree, changes: list[Change], exact: bool = False, one_step: bool = False
) -> None:
    """The changes turn `old` into `new`.

    An `exact` list does not name a file that was written again as it was. In `one_step`, a
    file that is still there under another name is never called deleted.
    """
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
        elif exact and before.kind != "other":
            assert before.content != after.content, f"{place} has the same content"
        if not (change and change["attributes"]):
            assert before.attributes == after.attributes, f"new attributes of {place} are not named"
        elif exact:
            assert before.attributes != after.attributes, f"{place} has the same attributes"
    for change in changes:
        place = change["path"]
        assert change["kind"] == (old if change["change"] == "deleted" else new)[place].kind
    if not one_step:
        return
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
        check(look(daemon.saved(before)), look(daemon.saved(after)), changes, one_step=True)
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


class States:
    """The files of views and checkpoints. Remembers those of deleted checkpoints."""

    def __init__(self, daemon: Daemon) -> None:
        self.daemon, self.kept = daemon, dict[str, Tree]()

    def files(self, state: str) -> Tree:
        if "@" not in state:
            return look(self.daemon.view(state))
        if state not in self.kept:
            self.kept[state] = look(self.daemon.saved(state))
        return self.kept[state]

    def forget(self, state: str) -> None:
        self.files(state)
        self.daemon.call("forget", checkpoint=state)

    def compare(self, view: str, other: str) -> dict[str, Any]:
        """Ask for a diff and check both lists against the files."""
        found = self.daemon.call("diff", view=view, **{"with": other})
        start = found["start"]
        for side, state in (("own", view), ("their", other)):
            # Without the start, nobody can tell whether a file was written again as it was
            exact = self.daemon.saved(start).exists()
            changes = read_changes(found[side])
            check(self.files(start), self.files(state), changes, exact=exact)
        return found

    def check_clashes(self, view: str, other: str) -> None:
        """Work out from the two lists which files both sides changed in different ways."""
        found = self.compare(view, other)
        own, their = (
            {change["was"]: change for change in found[side] if change["change"] != "added"}
            for side in ("own", "their")
        )
        trees = [self.files(view), self.files(other)]
        expected = set()
        for path in own.keys() & their.keys():
            one, two = own[path], their[path]
            match one["change"] == "deleted", two["change"] == "deleted":
                case False, False:
                    now = [tree[c["path"]] for tree, c in zip(trees, (one, two), strict=True)]
                    for part in ("content", "attributes"):
                        values = {getattr(file, part) for file in now}
                        if one[part] and two[part] and len(values) == 2:
                            expected.add((path, part))
                case True, False if two["content"] or two["change"] == "moved":
                    expected.add((path, "deleted_by_own"))
                case False, True if one["content"] or one["change"] == "moved":
                    expected.add((path, "deleted_by_their"))
        # New files have no path in common, and names and folders have to fit together as well
        others = {"moved", "name_taken", "circle"}
        reported = {
            (read_path(clash["base"]), reason)
            for clash in found["both"]
            for reason in clash["reasons"]
            if clash["base"] and reason not in others
        }
        assert reported == expected


def test_diff(daemon: Daemon) -> None:
    daemon.call("create", build=["target"])
    main = daemon.view()
    for name in ("same", "own", "their", "both", "agreed", "kept"):
        (main / name).write_text("old")
    daemon.call("branch", **{"from": "main"}, view="child")
    child = daemon.view("child")
    for view, name in ((child, "own"), (main, "their"), (child, "both"), (main, "both")):
        (view / name).write_text(f"new in {view.name}")
    for view in (main, child):
        (view / "agreed").write_text("new")
        # Written again as it was
        (view / "kept").write_text("old")
    daemon.call("checkpoint", view="child")
    # What no checkpoint holds yet counts as well, but not the build output
    (child / "own").rename(child / "moved")
    shutil.rmtree(child / "target", ignore_errors=True)
    (child / "target").mkdir(exist_ok=True)
    (child / "target/app").write_text("built")
    (main / "later").write_text("x")

    found = daemon.call("diff", view="child")
    assert found["start"] == "main@1"
    assert shorten(read_changes(found["own"])) == {
        "agreed": "changed",
        "both": "changed",
        "moved": "moved from own",
    }
    assert shorten(read_changes(found["their"])) == {
        "agreed": "changed",
        "both": "changed",
        "later": "added",
        "their": "changed",
    }
    both = {"reasons": ["content"], "kind": "file", "base": "both", "own": "both", "their": "both"}
    assert found["both"] == [both]

    # Two states of one view, and a view without a parent
    later = daemon.call("diff", view="child@1", **{"with": "child"})
    assert later["start"] == "child@1" and later["own"] == []
    assert shorten(read_changes(later["their"])) == {"moved": "moved from own"}
    daemon.call("checkpoint", view="main")
    (main / "newest").write_text("x")
    alone = daemon.call("diff", view="main")
    assert alone["start"] == "main@2"
    assert shorten(read_changes(alone["own"])) == {"newest": "added"}
    # Nothing is left of the snapshots it took
    assert not [path for path in (daemon.store / "workspaces/w/checkpoints").glob("*/.new*")]

    for view, other, error in (
        ("none", "main", "UnknownView"),
        ("child", "main@9", "UnknownCheckpoint"),
        ("child", "main@x", "InvalidCheckpoint"),
        ("../x", "main", "InvalidName"),
    ):
        assert refused(lambda a=view, b=other: daemon.call("diff", view=a, **{"with": b})) == error


def test_diff_of_branches_of_branches(daemon: Daemon) -> None:
    states = States(daemon)
    daemon.call("create")
    main = daemon.view()
    (main / "main").write_text("1")
    daemon.call("branch", **{"from": "main"}, view="a")
    (daemon.view("a") / "a").write_text("1")
    daemon.call("branch", **{"from": "a"}, view="deep")
    (daemon.view("deep") / "deep").write_text("1")
    (daemon.view("a") / "a").write_text("2")
    daemon.call("branch", **{"from": "main"}, view="b")
    (daemon.view("b") / "b").write_text("1")

    assert states.compare("deep", "a")["start"] == "a@1"
    found = states.compare("deep", "b")
    assert found["start"] == "main@1"
    assert shorten(found["own"]) == {"a": "added", "deep": "added"}
    assert shorten(found["their"]) == {"b": "added"}
    # The view in between is gone. "deep" still goes back to both checkpoints.
    daemon.call("discard", view="a")
    assert states.compare("deep", "b")["start"] == "main@1"
    assert daemon.call("diff", view="deep")["their"] == []
    daemon.call("discard", view="b")
    for checkpoint in ("a@1", "main@1"):
        assert (
            refused(lambda c=checkpoint: daemon.call("forget", checkpoint=c)) == "CheckpointInUse"
        )
    daemon.call("discard", view="deep")
    daemon.call("checkpoint", view="main")
    for checkpoint in ("a@1", "main@1"):
        daemon.call("forget", checkpoint=checkpoint)
    # Only their lists are left
    found = daemon.call("diff", view="deep@1", **{"with": "b@1"})
    assert found["start"] == "main@1"
    assert shorten(read_changes(found["own"])) == {"a": "added", "deep": "added"}


@pytest.mark.parametrize("seed", range(6))
def test_diff_after_random_work(daemon: Daemon, seed: int) -> None:
    """Views that branch from each other, compared with each other in any pair."""
    daemon.call("create")
    workers = {"main": Worker(daemon.view(), seed)}
    choose = workers["main"].random
    workers["main"].work(40)
    states, saved = States(daemon), list[str]()
    for number in range(4):
        parent = choose.choice(list(workers))
        name = f"view{number}"
        saved.append(daemon.call("branch", **{"from": parent}, view=name)["base"])
        workers[name] = Worker(daemon.view(name), seed * 100 + number)
        # Two views may use a name for different files
        workers[name].made = 1000
        for _ in range(4):
            view = choose.choice(list(workers))
            workers[view].work(choose.choice([1, 5, 15]))
            if choose.random() < 0.6:
                saved.append(daemon.call("checkpoint", view=view)["checkpoint"])
        for _ in range(4):
            states.check_clashes(*choose.choices([*saved, *workers], k=2))
        # The lists stay when checkpoints and views go
        if choose.random() < 0.3 and len(workers) > 1:
            view = choose.choice([name for name in workers if name != "main"])
            saved.append(daemon.call("discard", view=view)["checkpoint"])
            del workers[view]
        for state in choose.sample(saved, len(saved) // 3):
            with contextlib.suppress(Refused):
                states.forget(state)
                saved.remove(state)
