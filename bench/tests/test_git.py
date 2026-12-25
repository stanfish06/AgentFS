"""Git repositories in views: git merges them during a rebase (D12)."""

import json
import os
import shutil
import stat
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

import pytest

from .daemon import AGENT, REAL_ROOT, Daemon, refusal, wait_for
from .repositories import can_git, commit, git, make_project, read_state, start
from .work import lines, write

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)


def rebase(daemon: Daemon) -> Any:
    daemon.call("checkpoint", view="main")
    return daemon.call("rebase", view="child")


def about_git(answer: dict[str, Any]) -> dict[str, Any]:
    """The conflict in the repository."""
    (conflict,) = [each for each in answer["conflicts"] if each["path"] == ".git"]
    assert not conflict["merged"]
    return conflict


def is_whole(view: Path) -> bool:
    return git(view, "fsck", "--full", "--no-dangling", "--no-progress") == ""


def test_commits_of_both(daemon: Daemon) -> None:
    child, main = start(daemon), daemon.view()
    own = commit(child, "own", {"a": lines(l3="child"), "new": "child\n"})
    their = commit(main, "their", {"a": lines(l15="main"), "other": "main\n"})
    answer = rebase(daemon)
    assert answer["merged"] == [".git", "a"] and not answer["conflicts"]
    assert git(child, "status", "--porcelain") == ""
    assert git(child, "log", "-1", "--format=%P|%s|%an|%ce") == (
        f"{own} {their}|Merge branch 'main' of main@2|Agent|agent@localhost"
    )
    assert git(child, "show", "HEAD:a") + "\n" == lines(l3="child", l15="main")
    assert daemon.call("merge", view="child")
    assert read_state(main) == read_state(child)
    assert not daemon.leftovers()


def test_data_files_in_commits(daemon: Daemon) -> None:
    """Git merges the files of its commits with the same programs as the daemon does (D13)."""

    def package(**dependencies: str) -> str:
        return json.dumps({"dependencies": dependencies}, indent=2)

    main = make_project(daemon, {"package.json": package(b="1")})
    child = daemon.branch("child")
    commit(child, "own", {"package.json": package(b="1", c="1")})
    commit(main, "their", {"package.json": package(b="1", d="1")})
    answer = rebase(daemon)
    assert answer["merged"] == [".git", "package.json"] and not answer["conflicts"]
    both = package(b="1", c="1", d="1")
    assert (child / "package.json").read_text() == git(child, "show", "HEAD:package.json") == both
    assert git(child, "status", "--porcelain") == ""


def test_untouched_file_that_git_merged(daemon: Daemon) -> None:
    """Git follows files that got another name. Its commit can change a file that no side did."""
    main = make_project(daemon, {"a": lines()})
    write(main, {"b": lines(l1="b")})
    os.chown(main / "b", AGENT, AGENT)
    child = daemon.branch("child")
    # For git, a became b
    (child / "a").unlink()
    commit(child, "own")
    commit(main, "their", {"a": lines(l15="main")})
    answer = rebase(daemon)
    assert answer["merged"] == [".git", "b"] and not answer["conflicts"]
    assert git(child, "show", "HEAD:b") + "\n" == lines(l1="b", l15="main")
    assert (child / "b").read_text() == lines(l1="b", l15="main")
    assert git(child, "status", "--porcelain") == ""


def test_same_commits_on_both_sides(daemon: Daemon) -> None:
    """From the last common checkpoint alone, both sides seem to have changed the same place."""
    main = make_project(daemon, {"a": lines(), "b": lines(), "run": lines()})
    link(main, "a")
    commit(main, "link")
    git(main, "switch", "--quiet", "--create", "other")
    (main / "run").chmod(0o755)
    link(main, "b")
    commit(main, "other", {"a": lines(l3="other")})
    git(main, "switch", "--quiet", "main")
    child = daemon.branch("child")
    for view in (main, child):
        git(view, "merge", "--quiet", "--ff-only", "other")
    # The view goes on with one file, and takes the change back in the others
    (child / "run").chmod(0o644)
    link(child, "a")
    commit(child, "own", {"a": lines(l3="other", l4="child")})
    commit(main, "their", {"b": lines(l3="main")})
    assert not rebase(daemon)["conflicts"]
    assert (child / "a").read_text() == lines(l3="other", l4="child")
    assert stat.S_IMODE((child / "run").stat().st_mode) == 0o644
    assert str((child / "link").readlink()) == "a"
    assert git(child, "status", "--porcelain") == ""


def link(view: Path, target: str) -> None:
    (view / "link").unlink(missing_ok=True)
    (view / "link").symlink_to(target)
    os.chown(view / "link", AGENT, AGENT, follow_symlinks=False)


def test_change_in_the_second_of_an_add(daemon: Daemon) -> None:
    """Git compares times by the second. It looks into a file that is not older than the index."""
    child, main = start(daemon), daemon.view()
    begin = 0.0
    while int(begin) != int(time.time()):
        begin = time.time()
        (child / "a").write_text(lines(l3="one"))
        git(child, "add", "a")
        (child / "a").write_text(lines(l3="two"))
    commit(main, "their", {"b": lines(l3="main")})
    assert git(child, "status", "--porcelain") == "MM a"
    time.sleep(1.1)
    assert rebase(daemon)["merged"] == [".git"]
    assert git(child, "status", "--porcelain") == "MM a"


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


def test_new_view_while_git_runs(daemon: Daemon) -> None:
    """It gets the locks of the other view, but no git that would delete them."""
    main = make_project(daemon, {"a": lines(), "uv.lock": lines()})
    git(main, "init", "--quiet", "--bare", ".git/modules/lib")
    locks = ["index.lock", "refs/heads/main.lock", "objects/maintenance.lock", "gc.pid"]
    held = [Path(".git", *folder, name) for folder in ((), ("modules/lib",)) for name in locks]
    for lock in held:
        (main / lock).touch()
    child = daemon.branch("child")
    daemon.call("restore", checkpoint="main@1", view="again")
    for view in (child, daemon.view("again")):
        assert not [lock for lock in held if (view / lock).exists()]
        commit(view, "own", {"a": lines(l3="child"), "uv.lock": lines(l3="child")})
    assert all((main / lock).exists() for lock in held)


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

    commit(main, "their", {"b": lines(l3="main")})
    before = read_state(child)
    error = refusal(lambda: rebase(daemon))
    assert (str(error), error.view, error.path) == ("GitUnfinished", "child", ".git")
    assert "MERGE_HEAD" in error.message and read_state(child) == before
    git(child, "merge", "--abort")
    assert rebase(daemon)["merged"] == [".git"]


def test_unfinished_merge_in_the_parent(daemon: Daemon) -> None:
    """The view cannot take it over, and without it the parent would lose it in a merge."""
    child, main = start(daemon), daemon.view()
    commit(child, "own", {"b": lines(l3="child")})
    leave_merge(main)
    before = read_state(child)
    error = refusal(lambda: rebase(daemon))
    assert (str(error), error.view, error.path) == ("GitUnfinished", "main", ".git")
    assert "MERGE_HEAD" in error.message and read_state(child) == before
    git(main, "add", "a")
    git(main, "commit", "--quiet", "--no-edit")
    assert rebase(daemon)["merged"] == [".git"]


def test_commits_that_do_not_merge(daemon: Daemon) -> None:
    """They have a name in the view, so no later merge drops them."""
    child, main = start(daemon), daemon.view()
    names = [f"a file with a rather long name {number}" for number in range(100)]
    commit(main, "many", {name: lines() for name in names})
    git(main, "branch", "feature")
    rebase(daemon)
    tips = {}
    for view in (child, main):
        git(view, "switch", "--quiet", "feature")
        tips[view.name] = commit(view, "feature", {"a": lines(l3=view.name)})
        git(view, "switch", "--quiet", "main")
        commit(view, "all", {name: lines(l3=view.name) for name in names})
    # However many files there are to talk about
    message = about_git(rebase(daemon))["message"]
    assert "`git merge agentfs/main/heads/feature`" in message
    references = read_state(child).references
    assert references["refs/heads/feature"] == tips["child"]
    assert references["refs/agentfs/main/heads/feature"] == tips["main"]

    git(child, "add", "--all")
    git(child, "commit", "--quiet", "--no-edit")
    git(child, "switch", "--quiet", "feature")
    assert not can_git(child, "merge", "agentfs/main/heads/feature")
    commit(child, "together", {"a": lines(l3="both")})
    git(child, "switch", "--quiet", "main")
    daemon.call("resolve", view="child")
    daemon.call("merge", view="child")
    assert read_state(main) == read_state(child)

    # The names go once the commits came in
    for view in (child, main):
        commit(view, "next", {view.name: "next\n"})
    assert not rebase(daemon)["conflicts"]
    assert set(read_state(child).references) == {"refs/heads/feature", "refs/heads/main"}


def test_branches_and_folders_with_one_name(daemon: Daemon) -> None:
    """Git has a file for each branch, so there cannot be both `one` and `one/more`."""
    child, main = start(daemon), daemon.view()
    for name in ("one", "two/more"):
        git(main, "branch", name)
    rebase(daemon)
    commit(child, "own", {"a": lines(l3="child")})
    git(main, "branch", "--move", "one", "one/more")
    git(main, "branch", "--move", "two/more", "two")
    answer = rebase(daemon)
    assert answer["merged"] == [".git"] and not answer["conflicts"]
    names = {"refs/heads/main", "refs/heads/one/more", "refs/heads/two"}
    assert set(read_state(child).references) == names

    # The view goes on with a branch that the parent renames
    git(child, "switch", "--quiet", "two")
    own = commit(child, "own", {"b": lines(l3="child")})
    for new in ("two/more", "two/more/still"):
        git(main, "branch", "--move", "two/more" if new.endswith("still") else "two", new)
        their = commit_to(main, new)
        message = about_git(rebase(daemon))["message"]
        daemon.call("resolve", view="child")
        references = read_state(child).references
        assert references["refs/heads/two"] == own and f"refs/heads/{new}" not in references
        (name,) = [name for name, value in references.items() if value == their]
        assert name.startswith("refs/agentfs/main") and name.removeprefix("refs/") in message


def commit_to(view: Path, branch: str) -> str:
    """A commit without files. Returns its ID."""
    git(view, "switch", "--quiet", branch)
    made = commit(view, branch)
    git(view, "switch", "--quiet", "main")
    return made


def test_linked_worktrees(daemon: Daemon) -> None:
    """The files of one are about the branch that is checked out there."""
    child, main = start(daemon), daemon.view()
    git(main, "branch", "feature")
    rebase(daemon)
    git(child, "worktree", "add", "--quiet", "linked", "feature")
    commit_to(main, "feature")
    before = read_state(child)
    error = refusal(lambda: rebase(daemon))
    assert (str(error), error.view, error.path) == ("GitFailed", "child", ".git")
    assert "feature has other commits in main@3" in error.message and "linked" in error.message
    assert read_state(child) == before
    git(child, "-C", "linked", "switch", "--quiet", "--detach")
    assert rebase(daemon)["merged"] == [".git"]
    assert git(child, "-C", "linked", "status", "--porcelain") == ""
    git(child, "worktree", "remove", "linked")
    daemon.call("merge", view="child")

    # One that the parent made and works in comes as a whole
    git(main, "worktree", "add", "--quiet", "linked", "feature")
    write(main / "linked", {"a": lines(l3="main")})
    git(main, "-C", "linked", "commit", "--quiet", "--all", "--message", "in the worktree")
    commit(child, "own", {"b": lines(l3="child")})
    assert not rebase(daemon)["conflicts"]
    assert git(child, "-C", "linked", "status", "--porcelain") == ""
    assert git(child, "-C", "linked", "log", "-1", "--format=%s") == "in the worktree"


def test_branches_that_both_moved(daemon: Daemon) -> None:
    """Git merges one that nobody is on as well. Of a branch of a remote, the newer one counts."""
    main = make_project(daemon, {"a": lines()})
    first = git(main, "rev-parse", "HEAD")
    git(main, "branch", "feature")
    child = daemon.branch("child")
    tips = []
    for view in (child, main):
        git(view, "switch", "--quiet", "feature")
        tips.append(commit(view, "feature", {view.name: lines()}))
        git(view, "switch", "--quiet", "main")
    own, their = tips
    for view, here, there in ((child, own, first), (main, first, their)):
        git(view, "update-ref", "refs/remotes/hub/here", here)
        git(view, "update-ref", "refs/remotes/hub/there", there)
    answer = rebase(daemon)
    assert answer["merged"] == [".git"] and not answer["conflicts"]
    assert git(child, "log", "-1", "--format=%P", "feature") == f"{own} {their}"
    after = read_state(child)
    assert (after.branch, after.commit, set(after.files)) == ("refs/heads/main", first, {"a"})
    assert after.references["refs/remotes/hub/here"] == own
    assert after.references["refs/remotes/hub/there"] == their
    assert not after.dirty


def test_stashes(daemon: Daemon) -> None:
    """They are a list. The new ones of the view come first, then the new ones of the parent."""
    main = make_project(daemon, {"a": lines(), "b": lines()})

    def put_aside(view: Path, name: str) -> None:
        write(view, {"a": lines(l3=name)})
        git(view, "stash", "push", "--quiet", "--message", name)

    for name in ("oldest", "older", "old"):
        put_aside(main, name)
    child = daemon.branch("child")
    put_aside(child, "own")
    git(child, "stash", "drop", "--quiet", "stash@{3}")
    put_aside(main, "their")
    git(main, "stash", "drop", "--quiet", "stash@{2}")
    answer = rebase(daemon)
    assert answer["merged"] == [".git"] and not answer["conflicts"]
    left = git(child, "stash", "list", "--format=%gs").split("\n")
    assert left == ["On main: own", "On main: their", "On main: old"]
    git(child, "stash", "pop", "--quiet", "stash@{1}")
    assert (child / "a").read_text() == lines(l3="their")


def test_notes(daemon: Daemon) -> None:
    main = make_project(daemon, {"a": lines()})
    first = git(main, "rev-parse", "HEAD")
    second = commit(main, "second")
    child = daemon.branch("child")
    git(child, "notes", "add", "--message", "child", first)
    git(main, "notes", "add", "--message", "main", second)
    answer = rebase(daemon)
    assert answer["merged"] == [".git"] and not answer["conflicts"]
    assert git(child, "notes", "show", first) == "child"
    assert git(child, "notes", "show", second) == "main"

    # Only somebody who knows what they say can join two texts about one commit
    for view in (child, main):
        git(view, "notes", "add", "--force", "--message", f"{view.name} again", second)
    assert "agentfs/main/notes/commits" in about_git(rebase(daemon))["message"]
    assert git(child, "notes", "show", second) == "child again"
    assert not list((child / ".git").glob("NOTES_MERGE*"))
    git(child, "notes", "merge", "--quiet", "--strategy", "union", "agentfs/main/notes/commits")
    assert git(child, "notes", "show", second).split() == ["child", "again", "main", "again"]


def test_submodule(daemon: Daemon) -> None:
    """Its repository is in `.git/modules`, and its files are elsewhere."""
    child, main = start(daemon), daemon.view()
    write(main, {"lib/x": lines(), "lib/y": lines(), ".gitmodules": GITMODULES})
    for path in (main / "lib", main / "lib/x", main / "lib/y", main / ".gitmodules"):
        os.chown(path, AGENT, AGENT)
    git(main, "-C", "lib", "init", "--quiet", "--initial-branch", "main")
    commit_in_lib(main, {})
    git(main, "add", "--all")
    git(main, "submodule", "absorbgitdirs")
    commit(main, "with lib")
    # Rules name the files as they are in the view
    daemon.call("rules", rules=[{"path": "lib/y", "run": ["cp", "%B", "%A"]}])
    rebase(daemon)
    for view, line in ((child, "l3"), (main, "l15")):
        commit_in_lib(view, {"x": lines(**{line: view.name}), "y": lines(l3=view.name)})
    answer = rebase(daemon)
    assert answer["merged"] == [".git/modules/lib", "lib/x"] and not answer["conflicts"]
    assert (child / "lib/x").read_text() == lines(l3="child", l15="main")
    assert (child / "lib/y").read_text() == lines(l3="main")
    assert git(child, "-C", "lib", "status", "--porcelain") == ""
    assert git(child, "-C", "lib", "show", "--no-patch", "--format=%s") == (
        "Merge branch 'main' of main@3"
    )


GITMODULES = '[submodule "lib"]\n\tpath = lib\n\turl = ./lib\n'


def commit_in_lib(view: Path, files: dict[str, str]) -> None:
    write(view / "lib", files)
    git(view, "-C", "lib", "add", "--all")
    git(view, "-C", "lib", "commit", "--quiet", "--message", view.name)


def test_shallow_clone(daemon: Daemon) -> None:
    """Git lists the commits whose parents it did not fetch. Either side can fetch more or less."""
    main = make_project(daemon, {"a": lines(), "b": lines()})
    for number in range(4):
        commit(main, str(number), {"a": lines(l3=str(number))})
    git(main, "clone", "--quiet", "--depth", "1", "file:///tmp", "lib")
    child = daemon.branch("child")

    def names() -> list[str]:
        assert git(child, "-C", "lib", "fsck", "--full", "--no-dangling", "--no-progress") == ""
        return git(child, "-C", "lib", "log", "--format=%s").split("\n")

    commit_in_lib(child, {"b": lines(l3="child")})
    git(main, "-C", "lib", "fetch", "--quiet", "--depth", "3")
    answer = rebase(daemon)
    assert answer["merged"] == ["lib/.git"] and not answer["conflicts"]
    assert names() == ["child", "3", "2", "1"]

    git(child, "-C", "lib", "fetch", "--quiet", "--depth", "2")
    git(main, "-C", "lib", "fetch", "--quiet", "--unshallow")
    rebase(daemon)
    assert names() == ["child", "3", "2"]


@pytest.mark.parametrize("who", ["child", "main", "both"])
def test_garbage_collection(daemon: Daemon, who: str) -> None:
    """Objects that a side packed do not stay as files of their own."""
    child, main = start(daemon), daemon.view()
    for number in range(3):
        commit(main, f"their {number}", {"b": lines(l3=str(number))})
        commit(child, f"own {number}", {"a": lines(l3=str(number))})
    rebase(daemon)
    daemon.call("merge", view="child")

    commit(child, "own", {"a": lines(l3="child")})
    commit(main, "their", {"b": lines(l3="main")})
    for view in (child, main):
        if who in (view.name, "both"):
            git(view, "gc", "--quiet", "--prune=now")
    assert rebase(daemon)["merged"] == [".git"]
    assert is_whole(child)
    left = dict(line.split(": ") for line in git(child, "count-objects", "-v").splitlines())
    assert left["prune-packable"] == "0", left
    daemon.call("merge", view="child")
    assert read_state(main) == read_state(child) and is_whole(main)


def test_maintenance(daemon: Daemon) -> None:
    """Git makes files to find objects faster. Those of one side are about its objects."""
    main = make_project(daemon, {"a": lines(), "b": lines()})
    git(main, "maintenance", "run", "--quiet")
    child = daemon.branch("child")
    for number in range(8):
        commit(child, f"own {number}", {f"new {number}": "child\n"})
    commit(main, "their", {"a": lines(l3="main")})
    for view in (child, main):
        git(view, "maintenance", "run", "--quiet")
        assert is_whole(view)
    assert rebase(daemon)["merged"] == [".git"] and is_whole(child)
    daemon.call("merge", view="child")
    assert read_state(main) == read_state(child) and is_whole(main)
    git(main, "multi-pack-index", "verify")


def test_commit_that_only_a_log_names(daemon: Daemon) -> None:
    """Git keeps it for a while, so the view can go back to it."""
    child, main = start(daemon), daemon.view()
    dropped = commit(main, "dropped", {"a": lines(l3="dropped")})
    rebase(daemon)
    for view in (child, main):
        git(view, "reset", "--quiet", "--hard", "HEAD~1")
    git(main, "reflog", "expire", "--expire=now", "--all")
    git(main, "gc", "--quiet", "--prune=now")
    assert not can_git(main, "cat-file", "-e", dropped)
    commit(child, "own", {"a": lines(l3="child")})
    commit(main, "their", {"b": lines(l3="main")})
    assert rebase(daemon)["merged"] == [".git"]
    git(child, "reset", "--quiet", "--hard", dropped)
    assert (child / "a").read_text() == lines(l3="dropped") and is_whole(child)


def test_object_packed_in_two_ways(daemon: Daemon) -> None:
    child, main = start(daemon), daemon.view()
    git(child, "config", "core.looseCompression", "0")
    for view in (child, main):
        commit(view, view.name, {"new": lines()})
    answer = rebase(daemon)
    assert answer["merged"] == [".git"] and not answer["conflicts"]


def test_settings(daemon: Daemon) -> None:
    """The view gets what only the parent changed, and keeps its value of a key that both did."""
    main = make_project(daemon, {"a": lines()})
    for key in ("both", "gone", "moved", "kept"):
        git(main, "config", f"agent.{key}", "old")
    child = daemon.branch("child")
    git(child, "config", "agent.both", "child")
    git(child, "config", "agent.own", "child")
    git(child, "config", "--unset", "agent.kept")
    git(main, "config", "agent.both", "main")
    git(main, "config", "agent.moved", "main")
    git(main, "config", "--unset", "agent.gone")
    for part in ("heads", "tags"):
        git(main, "config", "--add", "remote.hub.fetch", f"+refs/{part}/*:refs/hub/{part}/*")
    git(main, "config", "url.a@host:x y.insteadOf", ' two\nlines # and "quotes" ')
    expected = read_state(main).settings | {"agent.both": ["child"], "agent.own": ["child"]}
    del expected["agent.kept"]
    answer = rebase(daemon)
    assert answer["merged"] == [".git"] and not answer["conflicts"]
    assert read_state(child).settings == expected


def test_programs_that_a_repository_names(daemon: Daemon) -> None:
    """Git starts none of them, or this rebase would fail or report a conflict."""
    main = make_project(daemon, {"a": lines(), ".gitattributes": "a merge=bad filter=bad\n"})
    child = daemon.branch("child")
    commit(child, "own", {"a": lines(l3="child")})
    commit(main, "their", {"a": lines(l15="main")})
    config, hooks = child / ".git/config", child / ".git/hooks"
    harmless = config.read_text()
    # The first one is the name that the daemon uses for itself
    for key in ("merge.agentfs.driver", "merge.bad.driver", "filter.bad.clean", "core.fsmonitor"):
        git(child, "config", key, "false")
    git(child, "config", "filter.bad.required", "true")
    for name in ("reference-transaction", "post-index-change", "pre-merge-commit", "commit-msg"):
        (hooks / name).write_text("#!/bin/sh\nexit 1\n")
        (hooks / name).chmod(0o755)
    answer = rebase(daemon)
    assert answer["merged"] == [".git", "a"] and not answer["conflicts"]
    shutil.rmtree(hooks)
    config.write_text(harmless)
    assert git(child, "show", "HEAD:a") + "\n" == lines(l3="child", l15="main")
    assert git(child, "status", "--porcelain") == ""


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


def test_repository_from_each_side(daemon: Daemon) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT)
    child, main = daemon.branch("child"), daemon.view()
    for view in (child, main):
        git(view, "init", "--quiet", "--initial-branch", "main")
        commit(view, view.name, {"both": lines(), view.name: lines()})
    answer = rebase(daemon)
    assert not answer["conflicts"]
    assert git(child, "status", "--porcelain") == ""
    assert git(child, "ls-files").split() == ["both", "child", "main"] and is_whole(child)


def test_first_commit_of_the_parent(daemon: Daemon) -> None:
    """The view has a repository without a commit."""
    daemon.call("create", uid=AGENT, gid=AGENT)
    child, main = daemon.branch("child"), daemon.view()
    for view in (child, main):
        git(view, "init", "--quiet", "--initial-branch", "main")
    write(child, {"own": lines()})
    git(child, "add", "own")
    their = commit(main, "first", {"a": lines()})
    assert not rebase(daemon)["conflicts"]
    assert git(child, "rev-parse", "main") == their
    assert git(child, "status", "--porcelain") == "A  own"


def test_undone_first_commit(daemon: Daemon) -> None:
    """What the view took out of the index after that stays out."""
    child, main = start(daemon), daemon.view()
    git(child, "update-ref", "-d", "HEAD")
    git(child, "rm", "--quiet", "--cached", "b")
    commit(main, "their", {"c": lines()})
    assert not rebase(daemon)["conflicts"]
    assert (read_state(child).staged or {}).keys() == {"a", "c"}


def test_repository_in_a_repository(daemon: Daemon) -> None:
    child, main = start(daemon), daemon.view()
    # Like a submodule, but each side goes on with it
    write(main, {"lib/x": lines()})
    for path in (main / "lib", main / "lib/x"):
        os.chown(path, AGENT, AGENT)
    git(main / "lib", "init", "--quiet", "--initial-branch", "main")
    commit(main / "lib", "first")
    commit(main, "with lib")
    rebase(daemon)
    for view, line in ((child, "l3"), (main, "l15")):
        commit(view / "lib", view.name, {"x": lines(**{line: view.name})})
        commit(view, view.name)
    assert "lib" in about_git(rebase(daemon))["message"]
    # Both repositories are whole, and the inner one is merged
    assert git(child / "lib", "status", "--porcelain") == ""
    assert (child / "lib/x").read_text() == lines(l3="child", l15="main")
    git(child, "add", "--all")
    git(child, "commit", "--quiet", "--no-edit")
    assert git(child, "status", "--porcelain") == ""
    daemon.call("resolve", view="child")
    daemon.call("merge", view="child")
    assert read_state(main) == read_state(child)


def test_merge_by_hand(daemon: Daemon) -> None:
    """A rule without a program is for an agent or person who merges the commits."""
    child, main = start(daemon), daemon.view()
    commit(child, "own", {"a": lines(l3="child")})
    their = commit(main, "their", {"b": lines(l3="main")})
    for number in (1, 2):
        write(main, {"a": lines(l3=f"main {number}")})
        git(main, "stash", "push", "--quiet")
    before, parent = read_state(child), read_state(main)
    daemon.call("rules", rules=[{"path": ".git"}])
    assert "refs/agentfs/main" in about_git(rebase(daemon))["message"]
    after = read_state(child)
    assert (after.commit, after.branch, after.staged) == (
        before.commit,
        before.branch,
        before.staged,
    )
    assert after.references == before.references | {
        "refs/agentfs/main/heads/main": their,
        "refs/stash": parent.stashes[0],
    }
    assert after.stashes == parent.stashes
    # The files came, so git sees what the parent changed
    assert after.dirty == {"b"}

    git(child, "stash", "clear")
    git(child, "checkout", "b")
    git(child, "merge", "--quiet", "agentfs/main/heads/main")
    daemon.call("resolve", view="child")
    commit(child, "next", {"a": lines(l4="child")})
    commit(main, "next", {"b": lines(l4="main")})
    rebase(daemon)
    assert set(read_state(child).references) == {"refs/heads/main", "refs/agentfs/main/heads/main"}
    assert read_state(child).references["refs/agentfs/main/heads/main"] == read_state(main).commit


def test_repository_that_git_cannot_read(daemon: Daemon) -> None:
    child, main = start(daemon), daemon.view()
    their = commit(main, "their", {"b": lines(l3="main")})
    (child / ".git/HEAD").write_text("nothing\n")
    error = refusal(lambda: rebase(daemon))
    assert (str(error), error.view, error.path) == ("GitFailed", "child", ".git")
    assert error.message.startswith("git ") and "in child" in error.message
    assert (child / "b").read_text() == lines()
    assert (child / ".git/HEAD").read_text() == "nothing\n"
    # The way out. It says enough to go on without the daemon's help.
    daemon.call("rules", rules=[{"path": ".git"}])
    assert f"HEAD of main@3 is {their}" in about_git(rebase(daemon))["message"]
    assert (child / "b").read_text() == lines(l3="main")
    assert (child / ".git/HEAD").read_text() == "nothing\n"


@pytest.mark.parametrize("name", ["config", "objects", "packed-refs", "shallow"])
def test_links_out_of_a_repository(daemon: Daemon, name: str) -> None:
    """Git would follow them to files of the host."""
    child, main = start(daemon), daemon.view()
    commit(child, "own", {"a": lines(l3="child")})
    commit(main, "their", {"b": lines(l3="main")})
    place = child / ".git" / name
    if place.is_dir():
        place.rename(child / "elsewhere")
        place.symlink_to("../elsewhere")
    else:
        place.unlink(missing_ok=True)
        place.symlink_to("/etc/passwd")
    error = refusal(lambda: rebase(daemon))
    assert (str(error), error.view, error.path) == ("GitFailed", "child", ".git")
    assert error.message == f"cannot read {name} in child: SymbolicLink"
    assert place.is_symlink() and (child / "b").read_text() == lines()


def test_deep_folders(daemon: Daemon) -> None:
    """An agent decides how deep the folders in a repository are."""
    main = make_project(daemon, {"a": lines(), "b": lines()})
    # Almost as deep as a path can say. btrfs would need a minute to list so many new ones, so
    # they are there before the first checkpoint.
    subprocess.run(["mkdir", "-p", main / ".git/refs" / "/".join(["x"] * 1900)], check=True)
    child = daemon.branch("child")
    commit(child, "own", {"a": lines(l3="child")})
    commit(main, "their", {"b": lines(l3="main")})
    assert rebase(daemon)["merged"] == [".git"]
    daemon.call("merge", view="child")
    assert read_state(main) == read_state(child)


def test_replaced_program(daemon: Daemon) -> None:
    """Somebody installs another version of the daemon while it runs. It goes on with its own."""
    program = daemon.store.parent / "agentfs"
    shutil.copy2(daemon.program, program)
    daemon.stop()
    daemon.program = program
    daemon.start()
    program.unlink()
    program.write_text("another version")
    child, main = start(daemon), daemon.view()
    commit(child, "own", {"a": lines(l3="child")})
    commit(main, "their", {"a": lines(l15="main")})
    assert rebase(daemon)["merged"] == [".git", "a"]


def test_owners(daemon: Daemon) -> None:
    child, main = start(daemon), daemon.view()
    commit(child, "own", {"a": lines(l3="child")})
    commit(main, "their", {"a": lines(l15="main")})
    git(main, "branch", "other")
    rebase(daemon)
    for here, folders, files in child.walk():
        for path in (here / name for name in folders + files):
            info = path.stat()
            assert (info.st_uid, info.st_gid) == (AGENT, AGENT), path
            is_object = "objects" in path.parts and path.is_file()
            expected = 0o755 if path.is_dir() else 0o444 if is_object else 0o644
            assert stat.S_IMODE(info.st_mode) == expected or "hooks" in path.parts, path
