"""Git repositories in views, which a rebase never mixes (D12)."""

import shutil
from typing import Any

import pytest

from .daemon import AGENT, REAL_ROOT, Daemon
from .repositories import commit, git, read_state, start
from .work import lines

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)


def rebase(daemon: Daemon) -> Any:
    daemon.call("checkpoint", view="main")
    return daemon.call("rebase", view="child")


def test_commits_of_both(daemon: Daemon) -> None:
    child, main = start(daemon), daemon.view()
    own = commit(child, "own", {"a": lines(l3="child"), "new": "child\n"})
    commit(main, "their", {"a": lines(l15="main"), "other": "main\n"})
    before = read_state(child)
    answer = rebase(daemon)
    assert answer["merged"] == ["a"]
    (conflict,) = answer["conflicts"]
    assert (conflict["path"], conflict["reasons"]) == (".git", ["content"])
    # The files are merged, the repository is the one of the view
    assert (child / "a").read_text() == lines(l3="child", l15="main")
    after = read_state(child)
    assert (after.commit, after.references, after.staged) == (own, before.references, before.staged)
    daemon.call("resolve", view="child")
    daemon.call("merge", view="child")
    assert read_state(main) == read_state(child)


def test_repository_on_one_side(daemon: Daemon) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT)
    child, main = daemon.branch("child"), daemon.view()
    git(main, "init", "--quiet", "--initial-branch", "main")
    commit(main, "first", {"a": lines()})
    assert not rebase(daemon)["conflicts"]
    assert read_state(child) == read_state(main)

    shutil.rmtree(child / ".git")
    commit(main, "their", {"a": lines(l3="main")})
    (conflict,) = rebase(daemon)["conflicts"]
    assert (conflict["path"], conflict["reasons"]) == (".git", ["deleted_by_own"])
