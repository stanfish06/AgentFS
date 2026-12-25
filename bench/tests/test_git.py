"""Git repositories in views, which a rebase never mixes (D12)."""

import shutil
import threading
from pathlib import Path
from typing import Any

import pytest

from .daemon import AGENT, REAL_ROOT, Daemon, refusal, wait_for
from .repositories import can_git, commit, git, read_state, start
from .work import lines, write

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


def test_locks(daemon: Daemon) -> None:
    """A lock says that git is at work in a view."""
    child, main = start(daemon), daemon.view()
    commit(main, "their", {"b": lines(l3="main")})
    lock, their_lock = child / ".git/index.lock", main / ".git/index.lock"

    # Git in the parent does not keep the view waiting. The copy of its lock would never go.
    their_lock.touch()
    lock.touch()
    before = read_state(child)
    error = refusal(lambda: rebase(daemon))
    assert (str(error), error.view, error.path) == ("GitBusy", "child", ".git/index.lock")
    assert read_state(child) == before
    remover = threading.Timer(0.3, lock.unlink)
    remover.start()
    rebase(daemon)
    remover.join()
    assert not lock.exists()
    assert read_state(child).commit == read_state(main).commit

    commit(child, "own", {"a": lines(l3="child")})
    error = refusal(lambda: daemon.call("merge", view="child"))
    assert (str(error), error.view, error.path) == ("GitBusy", "main", ".git/index.lock")
    their_lock.unlink()
    daemon.call("merge", view="child")
    assert read_state(main) == read_state(child)


def test_merge_beside_a_running_git(daemon: Daemon) -> None:
    """Git in the parent can end what it does when the view did nothing with git."""
    child, main = start(daemon), daemon.view()
    write(child, {"notes": "child\n"})
    hook = main / ".git/hooks/pre-commit"
    hook.write_text("#!/bin/sh\nwhile ! [ -e go ]; do sleep 0.02; done\n")
    hook.chmod(0o755)
    write(main, {"a": lines(l3="main")})
    command = ("commit", "--quiet", "--all", "--message", "their")
    committer = threading.Thread(target=git, args=(main, *command))
    committer.start()
    wait_for(main / ".git/index.lock")
    daemon.call("merge", view="child")
    (main / "go").touch()
    committer.join()
    assert git(main, "log", "-1", "--format=%s") == "their"
    assert git(main, "status", "--porcelain").split("\n") == ["?? go", "?? notes"]
    assert not list((child / ".git").glob("*.lock"))


def leave_merge(view: Path) -> None:
    """Begin a merge that git cannot finish alone."""
    git(view, "switch", "--quiet", "--create", "other")
    commit(view, "other", {"a": lines(l3="other")})
    git(view, "switch", "--quiet", "main")
    commit(view, "own", {"a": lines(l3=view.name)})
    assert not can_git(view, "merge", "other")


def test_unfinished_merge(daemon: Daemon) -> None:
    child, main = start(daemon), daemon.view()
    leave_merge(child)
    # What the parent did outside of its repository can come
    write(main, {"notes": "main\n"})
    assert rebase(daemon)["conflicts"] == []
    assert (child / "notes").exists() and can_git(child, "rev-parse", "--verify", "MERGE_HEAD")
    # In the parent, nobody would go on with the merge
    error = refusal(lambda: daemon.call("merge", view="child"))
    assert (str(error), error.view, error.path) == ("GitUnfinished", "child", ".git/MERGE_HEAD")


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
