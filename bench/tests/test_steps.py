"""Merge steps: programs that put two versions of a file together during a rebase."""

import os
import subprocess
from pathlib import Path
from typing import Any

import pytest

from .daemon import AGENT, REAL_ROOT, Daemon
from .work import lines, look, look_at, write

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)


def fork(daemon: Daemon, base: dict[str, str], own: dict[str, str], their: dict[str, str]) -> Path:
    """A branch with files that both sides changed. Its own changes are not saved."""
    daemon.call("create", uid=AGENT, gid=AGENT)
    write(daemon.view(), base)
    child = daemon.branch("child")
    write(child, own)
    write(daemon.view(), their)
    daemon.call("checkpoint", view="main")
    return child


def by_path(answer: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return {conflict["path"]: conflict for conflict in answer["conflicts"]}


def test_lines(daemon: Daemon) -> None:
    child = fork(
        daemon,
        {"text": lines(), "moved": lines(), "same place": lines(), "binary": "a\0" + lines()},
        {
            "text": lines(l15="child"),
            "moved": lines(l15="child"),
            "same place": lines(l3="child", l15="child"),
            "binary": "a\0" + lines(l15="child"),
        },
        {
            "text": lines(l3="main"),
            "moved": lines(l3="main"),
            "same place": lines(l3="main"),
            "binary": "a\0" + lines(l3="main"),
        },
    )
    (child / "text").chmod(0o750)
    os.chown(child / "text", AGENT, AGENT)
    (child / "moved").rename(child / "folder")
    before = look(child)
    answer = daemon.call("rebase", view="child")
    assert (child / "text").read_text() == lines(l3="main", l15="child")
    assert (child / "folder").read_text() == lines(l3="main", l15="child")
    assert (child / "text").stat().st_mode & 0o777 == 0o750
    assert (child / "text").stat().st_uid == AGENT
    assert sorted(answer["merged"]) == ["folder", "text"]
    assert answer["files"] == {"added": 0, "changed": 2, "moved": 0, "deleted": 0}

    conflicts = by_path(answer)
    assert conflicts.keys() == {"same place", "binary"}
    # What the step could do lies next to the versions, with markers for the rest
    assert conflicts["same place"]["merged"] and not conflicts["binary"]["merged"]
    folder = Path(conflicts["same place"]["folder"])
    assert {each.name for each in folder.iterdir()} == {"base", "own", "their", "merged"}
    marked = "<<<<<<< child\nchild\n=======\nmain\n>>>>>>> main@2"
    assert (folder / "merged").read_text() == lines(l3=marked, l15="child")
    assert look_at(folder / "merged").attributes == look_at(child / "same place").attributes
    for name in ("same place", "binary"):
        assert look(child)[name] == before[name]

    # Only what the rebase wrote is new, and the log has nothing about the first try
    assert [(each["op"], each["from"]) for each in daemon.call("log", view="child")] == [
        ("checkpoint", "main@1"),
        ("rebase", daemon.call("checkpoints", view="child")[0]["checkpoint"]),
    ]
    write(child, {"same place": lines(l3="both", l15="child")})
    daemon.call("resolve", view="child")
    assert daemon.call("merge", view="child")["files"]["changed"] == 3
    assert (daemon.view() / "text").read_text() == lines(l3="main", l15="child")
    assert daemon.leftovers() == []


def test_result_like_one_side(daemon: Daemon) -> None:
    """The branch already has what the parent changed."""
    both, main = lines(l3="main", l15="child"), lines(l3="main")
    child = fork(
        daemon, {"a": lines(), "b": lines()}, {"a": both, "b": main}, {"a": main, "b": both}
    )
    before = look(child)
    answer = daemon.call("rebase", view="child")
    assert answer["merged"] == [] and answer["conflicts"] == []
    assert look(child)["a"] == before["a"]
    assert (child / "b").read_text() == both


def test_repository_is_left_alone(daemon: Daemon) -> None:
    """Merging its files one by one could break it (D12)."""
    files = [".git/config", "modules/x/.git/config"]
    child = fork(
        daemon,
        dict.fromkeys(files, lines()),
        dict.fromkeys(files, lines(l3="own")),
        dict.fromkeys(files, lines(l15="their")),
    )
    answer = daemon.call("rebase", view="child")
    assert answer["merged"] == [] and by_path(answer).keys() == set(files)
    assert (child / files[0]).read_text() == lines(l3="own")


def test_git_settings_of_the_host(daemon: Daemon) -> None:
    """A repository around the store does not matter."""
    child = fork(daemon, {"a": "1\n"}, {"a": "own\n"}, {"a": "their\n"})
    subprocess.run(["git", "init", "-q", daemon.store], check=True)
    subprocess.run(
        ["git", "-C", daemon.store, "config", "merge.conflictStyle", "diff3"], check=True
    )
    conflict = by_path(daemon.call("rebase", view="child"))["a"]
    marked = "<<<<<<< child\nown\n=======\ntheir\n>>>>>>> main@2\n"
    assert (Path(conflict["folder"]) / "merged").read_text() == marked
    assert (child / "a").read_text() == "own\n"
