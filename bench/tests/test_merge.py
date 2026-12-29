"""Merges into the parent, compared with what the files of both sides say."""

import os
import subprocess
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from .daemon import AGENT, REAL_ROOT, XFS, Daemon, Refused, Sandbox, check_build_folder, refused
from .lists import summary
from .model import Family
from .work import IMMUTABLE, look, set_flag, without_inodes, write

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)

NOTHING = {"added": 0, "changed": 0, "moved": 0, "deleted": 0}


def saved(daemon: Daemon, view: str) -> list[str]:
    return [each["checkpoint"] for each in daemon.call("checkpoints", view=view)]


def base(daemon: Daemon, view: str) -> str:
    return next(each["base"] for each in daemon.call("views") if each["view"] == view)


def same_files(one: Path, two: Path) -> bool:
    return without_inodes(look(one)) == without_inodes(look(two))


def test_merge(daemon: Daemon) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT, build=["target"])
    main = daemon.view()
    write(main, {"own": "1", "their": "1", "docs/a": "1", "docs/b": "1", "gone": "1"})
    child = daemon.branch("child")
    write(main, {"target/app": "of main", "their": "2", "later": "1"})
    (main / "docs").rename(main / "text")
    write(child, {"target/app": "of child", "own": "2", "new/file": "1", "docs/b": "2"})
    (child / "docs/a").rename(child / "a")
    (child / "gone").unlink()
    (child / "own").chmod(0o700)
    os.setxattr(child / "own", "user.note", b"x")
    before = {name: look(daemon.view(name)) for name in ("main", "child")}

    answer = daemon.call("merge", view="child", by="agent 7", note="new file")
    assert answer.pop("paused_us") == 0
    assert answer == {
        "checkpoint": "main@3",
        "files": {"added": 2, "changed": 2, "moved": 1, "deleted": 1},
        "taken_in": {"added": 1, "changed": 1, "moved": 1, "deleted": 0},
    }
    for view, name in ((main, "main"), (child, "child")):
        check_build_folder(view / "target")
        # Each keeps its own build output
        assert (view / "target/app").read_text() == f"of {name}"
        (view / "target/app").unlink()
        assert {
            str(path.relative_to(view)): path.read_text()
            for path in view.rglob("*")
            if path.is_file()
        } == {"own": "2", "their": "2", "later": "1", "a": "1", "text/b": "2", "new/file": "1"}
    assert same_files(main, child)
    assert (main / "own").stat().st_mode & 0o777 == 0o700
    assert os.getxattr(main / "own", "user.note") == b"x"
    assert (main / "new/file").stat().st_uid == (child / "new/file").stat().st_uid

    # Both were saved before and after, and the log says who did what
    for view, expected in {
        "main": [
            ("main@1", "branch", None, "", "branch child"),
            ("main@2", "checkpoint", None, "agent 7", "before the merge of child"),
            ("main@3", "merge", "child@1", "agent 7", "new file"),
        ],
        "child": [
            ("child@1", "checkpoint", None, "agent 7", "before the merge into main"),
            ("child@2", "rebase", "main@3", "agent 7", ""),
        ],
    }.items():
        log = daemon.call("log", view=view)
        fields = ("checkpoint", "op", "with", "by", "note")
        assert [tuple(each[field] for field in fields) for each in log] == expected
    for name, checkpoint in (("main", "main@2"), ("child", "child@1")):
        assert look(daemon.saved(checkpoint)).keys() == {
            path
            for path in before[name]
            if not path.startswith("target/") and not (XFS and path == "target")
        }
    assert summary(daemon, "main@3") == {
        "a": "moved from text/a",
        "gone": "deleted",
        "new": "added",
        "new/file": "added",
        "own": "changed",
        "text/b": "changed",
    }
    assert summary(daemon, "child@2") == {
        "later": "added",
        "text": "moved from docs",
        "their": "changed",
    }

    # The branch goes on from there. Without changes it leaves everything alone.
    assert base(daemon, "child") == "main@3"
    compared = daemon.call("diff", view="child")
    assert compared == {"start": "main@3", "own": [], "their": [], "both": []}
    answer = daemon.call("merge", view="child")
    assert answer == {"checkpoint": None, "files": NOTHING, "taken_in": NOTHING, "paused_us": 0}
    assert (saved(daemon, "main")[-1], saved(daemon, "child")[-1]) == ("main@3", "child@2")
    # With nothing new in the parent, one checkpoint of the branch is enough
    write(child, {"own": "3"})
    answer = daemon.call("merge", view="child")
    assert answer["files"] == NOTHING | {"changed": 1} and answer["taken_in"] == NOTHING
    assert len(saved(daemon, "child")) == 3 and same_files(main, child)
    assert daemon.call("diff", view="child")["own"] == []


@pytest.mark.parametrize(
    ("own", "their", "conflicts"),
    [
        ({"file": "child"}, {"file": "main"}, 1),
        ({"new": "child"}, {"new": "main"}, 1),
        ({"file": "child"}, {"file": None}, 1),
        ({"file": None}, {"file": "main"}, 1),
        # No conflict, but the file that comes out is in neither of the two
        ({"file": "child"}, {"file": 0o600}, 0),
        ({"folder/new": "child"}, {"folder/inside": None, "folder": None}, 0),
        # What both did, and work in different files
        ({"file": "both"}, {"file": "both"}, None),
        ({"file": None}, {"file": None}, None),
        ({"folder/new": "child"}, {"folder/other": "main", "folder": 0o700}, None),
    ],
)
def test_rebase_first(
    daemon: Daemon,
    own: dict[str, str | int | None],
    their: dict[str, str | int | None],
    conflicts: int | None,
) -> None:
    """A merge only takes files as one side has them. Everything else has to be looked at in
    the branch first."""
    daemon.call("create")
    main = daemon.view()
    write(main, {"file": "1", "folder/inside": "1", "other": "1"})
    child = daemon.branch("child")
    write(child, {"other": "child"})
    for view, changes in ((child, own), (main, their)):
        for name, change in changes.items():
            if isinstance(change, str):
                write(view, {name: change})
            elif change is not None:
                (view / name).chmod(change)
            elif (view / name).is_dir():
                (view / name).rmdir()
            else:
                (view / name).unlink()

    before = [look(view) for view in (main, child)]
    if conflicts is not None:
        assert refused(lambda: daemon.call("merge", view="child")) == "RebaseFirst"
        assert [look(view) for view in (main, child)] == before
        # What the parent had not saved is saved now, or the rebase would not see it
        assert saved(daemon, "main") == ["main@1", "main@2"] and saved(daemon, "child") == []
        assert refused(lambda: daemon.call("merge", view="child")) == "RebaseFirst"
        assert saved(daemon, "main") == ["main@1", "main@2"]
        assert len(daemon.call("rebase", view="child")["conflicts"]) == conflicts
        if conflicts:
            assert refused(lambda: daemon.call("merge", view="child")) == "OpenConflicts"
            daemon.call("resolve", view="child")
    assert daemon.call("merge", view="child")["checkpoint"]
    assert same_files(main, child) and (main / "other").read_text() == "child"


def test_strict(daemon: Daemon) -> None:
    """For a parent that may only get what somebody tested as it is."""
    daemon.call("create")
    main = daemon.view()
    write(main, {"own": "1", "their": "1"})
    child = daemon.branch("child")
    write(child, {"own": "2"})
    assert daemon.call("merge", view="child", strict=True)["checkpoint"]
    write(child, {"own": "3"})
    write(main, {"their": "2"})
    assert refused(lambda: daemon.call("merge", view="child", strict=True)) == "RebaseFirst"
    assert daemon.call("rebase", view="child")["files"] == NOTHING | {"changed": 1}
    assert daemon.call("merge", view="child", strict=True)["taken_in"] == NOTHING
    assert same_files(main, child)


def test_parents_of_parents(daemon: Daemon) -> None:
    daemon.call("create")
    main = daemon.view()
    write(main, {"file": "1"})
    parent, sibling = daemon.branch("parent"), daemon.branch("sibling")
    child = daemon.branch("child", "parent")
    write(child, {"child": "1"})
    write(sibling, {"sibling": "1"})
    assert daemon.call("merge", view="child")["checkpoint"] == "parent@3"
    assert (parent / "child").exists() and not (main / "child").exists()
    assert daemon.call("merge", view="parent")["checkpoint"] == "main@4"
    # Another branch gets it with its next rebase
    assert daemon.call("rebase", view="sibling")["files"] == NOTHING | {"added": 1}
    assert daemon.call("merge", view="sibling", strict=True)["checkpoint"] == "main@6"
    assert {path.name for path in main.iterdir()} == {"file", "child", "sibling"}
    # What a view goes back to stays
    for checkpoint in ("main@4", "main@6", "child@1", "parent@3"):
        assert (
            refused(lambda c=checkpoint: daemon.call("forget", checkpoint=c)) == "CheckpointInUse"
        )

    # When the parent is gone, a rebase finds the one above it
    write(child, {"child": "2"})
    daemon.call("discard", view="parent")
    assert refused(lambda: daemon.call("merge", view="child")) == "RebaseFirst"
    assert daemon.call("rebase", view="child")["base"] == "main@6"
    assert daemon.call("merge", view="child")["checkpoint"] == "main@8"
    assert (main / "child").read_text() == "2" and same_files(main, child)

    for fields, error in (
        ({"view": "main"}, "NoParent"),
        ({"view": "none"}, "UnknownView"),
        ({"view": "../x"}, "InvalidName"),
        ({}, "MissingField"),
        ({"view": "child", "note": "x" * 5000}, "NoteTooLong"),
    ):
        assert refused(lambda f=fields: daemon.call("merge", **f)) == error


@pytest.mark.skipif(XFS, reason="requires Btrfs subvolumes")
def test_subvolume_in_the_parent(daemon: Daemon) -> None:
    """No checkpoint can hold it, so nothing is merged. The answer says where it is."""
    daemon.call("create")
    main = daemon.view()
    write(main, {"file": "1"})
    child = daemon.branch("child")
    write(child, {"file": "2"})
    subprocess.run(["btrfs", "-q", "subvolume", "create", main / "volume"], check=True)
    with pytest.raises(Refused, match="NestedSubvolume") as caught:
        daemon.call("merge", view="child")
    assert (caught.value.view, caught.value.folders) == ("main", ["volume"])
    assert (main / "file").read_text() == "1"
    (main / "volume").rmdir()
    assert daemon.call("merge", view="child")["checkpoint"] == "main@4"


def test_moved_build_folder(daemon: Daemon) -> None:
    """The branch renames a folder in which the parent has a build folder."""
    daemon.call("create", build=["web/dist"])
    main = daemon.view()
    write(main, {"web/page": "1"})
    child = daemon.branch("child")
    write(main, {"web/dist/out": "built"})
    (child / "web/dist").rmdir()
    (child / "web").rename(child / "site")
    daemon.call("merge", view="child")
    assert look(main).keys() == look(child).keys() == {"site", "site/page"}
    assert daemon.leftovers() == []


def test_sandboxes_of_both(daemon: Daemon, sandbox: Callable[[str], Sandbox]) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT)
    write(daemon.view(), {"file": "1"})
    child = daemon.branch("child")
    boxes = {name: sandbox(name) for name in ("main", "child")}
    for name, box in boxes.items():
        daemon.call("attach", view=name, cgroup=str(box.cgroup))
        # Writes all the time, each in a file of its own
        script = f"while :; do echo x >>of-{name}; done"
        box.run(["sh", "-c", script], daemon.view(name))
    for number in range(20):
        write(child, {"file": f"{number}"})
        assert daemon.call("merge", view="child")["paused_us"] > 0
        assert not any(box.frozen for box in boxes.values())
        new = daemon.saved(base(daemon, "child"))
        assert (new / "file").read_text() == f"{number}"
        # It holds what both had written until then
        names = {path.name for path in new.iterdir()}
        assert names <= {"file", "of-main", "of-child"}
    assert names == {"file", "of-main", "of-child"}


def test_merge_that_fails(daemon: Daemon) -> None:
    daemon.call("create")
    main = daemon.view()
    write(main, {f"{side}{n}": "1" for side in ("own", "their") for n in range(20)})
    child = daemon.branch("child")
    write(child, {f"own{n}": "2" for n in range(20)})
    write(main, {f"their{n}": "2" for n in range(20)})
    before = {name: without_inodes(look(daemon.view(name))) for name in ("main", "child")}

    def is_as_before(name: str) -> bool:
        return without_inodes(look(daemon.view(name))) == before[name]

    # Not even root can replace this file. Neither side has changed.
    set_flag(main / "own12", IMMUTABLE)
    assert refused(lambda: daemon.call("merge", view="child")) == "NotPermitted"
    assert is_as_before("main") and is_as_before("child")
    assert saved(daemon, "main") == ["main@1"] and saved(daemon, "child") == []
    set_flag(main / "own12", 0)
    # When only the branch cannot be written, the parent keeps the changes
    set_flag(child / "their12", IMMUTABLE)
    answer = daemon.call("merge", view="child")
    assert answer["taken_in"] is None and answer["files"] == NOTHING | {"changed": 20}
    assert is_as_before("child") and base(daemon, "child") == "main@1"
    after = look(main)
    assert {path: file.content for path, file in after.items() if path.startswith("own")} == {
        path: file.content for path, file in look(child).items() if path.startswith("own")
    }
    # The log of the parent names the state that was merged
    assert daemon.call("log", view="main")[-1]["with"] == saved(daemon, "child")[-1]
    assert daemon.leftovers() == []
    set_flag(child / "their12", 0)
    # There is nothing to merge any more, and a rebase brings the rest
    assert daemon.call("merge", view="child")["checkpoint"] is None
    answer = daemon.call("rebase", view="child")
    assert answer["conflicts"] == [] and answer["files"] == NOTHING | {"changed": 20}
    assert same_files(main, child)


def test_agents_that_merge_at_once(daemon: Daemon) -> None:
    """Each writes files of its own, and a line into one that all of them change."""
    agents, rounds = 6, 8
    daemon.call("create", uid=AGENT, gid=AGENT)
    main = daemon.view()
    write(main, {"shared": "", "src/file": "1"})

    def agent(number: int) -> int:
        name, waits = f"agent{number}", 0
        view = daemon.branch(name)
        for turn in range(rounds):
            line = f"{number} {turn}\n"
            write(view, {f"src/{number}": line, f"new/{number}/{turn}": line})
            write(view, {"shared": (view / "shared").read_text() + line})
            while True:
                try:
                    daemon.call("merge", view=name, by=name, note=line)
                    break
                except Refused as error:
                    assert str(error) == "RebaseFirst"
                waits += 1
                for conflict in daemon.call("rebase", view=name)["conflicts"]:
                    # Only here did two change the same file. The agent puts both together.
                    assert conflict["path"] == "shared"
                    their = Path(conflict["folder"]) / "their"
                    write(view, {"shared": their.read_text() + line})
                    daemon.call("resolve", view=name, path="shared")
        return waits

    with ThreadPoolExecutor(agents) as pool:
        waits = list(pool.map(agent, range(agents)))
    assert sum(waits) > 0
    lines = (main / "shared").read_text().splitlines(keepends=True)
    expected = [f"{number} {turn}\n" for number in range(agents) for turn in range(rounds)]
    # Every line once, and those of each agent in their order
    assert sorted(lines) == sorted(expected)
    assert [line for line in lines if line.startswith("0 ")] == expected[:rounds]
    for line in expected:
        number, turn = line.split()
        assert (main / f"new/{number}/{turn}").read_text() == line
    merges = [each for each in daemon.call("log", view="main") if each["op"] == "merge"]
    assert [each["note"] for each in merges] == lines
    assert daemon.leftovers() == []


@pytest.mark.parametrize("seed", range(6))
def test_random_merges(daemon: Daemon, seed: int) -> None:
    family = Family(daemon, seed)
    choose = family.random
    family.workers["main"].work(50)
    for name in ("one", "two"):
        family.branch("main", name)
    family.workers["one"].work(5)
    family.branch("one", "deep")
    for _ in range(12):
        for view, worker in family.workers.items():
            worker.work(choose.choice([0, 1, 4]))
            if choose.random() < 0.5:
                family.save(view)
        view = choose.choice(["one", "two", "deep"])
        if not family.merge(view, strict=choose.random() < 0.2):
            # What a rebase brought does not stand in the way any more
            family.rebase(view)
            assert family.merge(view, strict=True)
    assert family.seen["merged"] > 0, family.seen
