"""Random work with git in a view and its parent, and the rules for what it becomes (D12)."""

import json
import random
from collections import defaultdict
from dataclasses import asdict
from typing import Any

import pytest

from .daemon import REAL_ROOT, Daemon
from .lists import read_changes
from .repositories import Coder, State, can_git, git, in_view, read_state, start

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)

# Holds the names of commits that did not come together
KEPT = "refs/agentfs/"


class History:
    """Two views with random git histories."""

    def __init__(self, daemon: Daemon, seed: int) -> None:
        self.daemon, self.random = daemon, random.Random(seed)
        self.child = start(daemon)
        self.main = daemon.view()
        self.coders = {
            view.name: Coder(view, self.random.randrange(10**9), view.name)
            for view in (self.main, self.child)
        }
        self.base = read_state(self.main)
        # What the daemon said about the repository, if there is a conflict in it
        self.said = ""
        self.seen = defaultdict[str, int](int)

    def reaches(self, new: str | None, old: str) -> bool:
        if new is None:
            return False
        return new == old or can_git(self.child, "merge-base", "--is-ancestor", old, new)

    def rebase(self) -> None:
        base, own, their = self.base, read_state(self.child), read_state(self.main)
        self.daemon.call("checkpoint", view="main")
        # A side can have moved a file long ago, and git can have written it anew since
        found = self.daemon.call("diff", view="child")
        changes = read_changes(found["own"]) + read_changes(found["their"])
        moved = {
            name
            for change in changes
            if change["was"] != change["path"]
            for name in (change["was"], change["path"])
        }
        answer = self.daemon.call("rebase", view="child")
        new = read_state(self.child)
        try:
            self.check(base, own, their, new, answer, moved)
        except AssertionError:
            for name, state in {"base": base, "own": own, "their": their, "new": new}.items():
                print(name)
                for field, value in asdict(state).items():
                    print("   ", field, json.dumps(value, default=sorted))
            print(json.dumps(answer), sorted(moved))
            for command in (["log", "--graph", "--oneline", "--all"], ["status"], ["reflog"]):
                done = in_view(self.child, "git", *command)
                print("$ git", *command, "\n" + done.stdout + done.stderr)
            raise
        self.base = read_state(self.main)
        if answer["conflicts"]:
            self.finish(own, their)

    def finish(self, own: State, their: State) -> None:
        """Do what an agent has to do after a conflict."""
        if read_state(self.child).staged is None:
            git(self.child, "add", "--all")
        if can_git(self.child, "rev-parse", "--verify", "MERGE_HEAD"):
            git(self.child, "commit", "--quiet", "--no-edit")
            parents = git(self.child, "show", "--no-patch", "--format=%P").split()
            assert parents == [own.commit, their.commit]
        self.daemon.call("resolve", view="child")

    def merge(self) -> None:
        """Nothing changed since the rebase, so the parent becomes what the view is."""
        before = read_state(self.child)
        self.daemon.call("merge", view="child")
        assert read_state(self.main) == before == read_state(self.child)
        assert git(self.main, "fsck", "--full", "--no-dangling", "--no-progress") == ""
        self.base = before

    # --- the rules ---

    def check(
        self,
        base: State,
        own: State,
        their: State,
        new: State,
        answer: dict[str, Any],
        moved: set[str],
    ) -> None:
        checked = in_view(self.child, "git", "fsck", "--full", "--no-dangling", "--no-progress")
        assert checked.returncode == 0 and checked.stdout == "", checked.stdout + checked.stderr
        conflicts = {each["path"]: each for each in answer["conflicts"]}
        self.said = conflicts.get(".git", {}).get("message", "")

        self.check_head(base, own, their, new)
        for name in base.references | own.references | their.references | new.references:
            if name not in ("refs/stash", new.branch) and not name.startswith(KEPT):
                self.check_reference(name, base, own, their, new)
        # No commit gets lost, also when it did not come together with the others
        assert own.commits - base.commits <= new.commits
        assert their.commits - base.commits <= new.commits
        if self.said or ".git" in answer["merged"]:
            self.check_kept(own, new)
        assert new.stashes == self.stashes(base, own, their)
        assert new.settings == self.settings(base, own, their)

        if conflicts:
            self.seen["conflict"] += 1
            return
        self.seen["clean" if not new.dirty else "dirty"] += 1
        for path in own.here | their.here | new.here | new.files:
            # The daemon knows better than git which file is which after a move
            if path not in moved:
                self.check_file(path, base, own, their, new, ".git" in answer["merged"])
                self.check_staged(path, base, own, their, new)

    def check_head(self, base: State, own: State, their: State, new: State) -> None:
        heads = [(state.branch, state.commit) for state in (base, own, their, new)]
        if heads[2] == heads[0]:
            assert heads[3] == heads[1]
        elif heads[1] == heads[0]:
            if heads[3] != heads[2]:
                assert (new.branch, new.commit) == (None, their.commit)
                assert self.is_refused(their.branch or "", new)
        else:
            assert new.branch == own.branch
            assert own.commit and their.commit and new.commit
            self.check_joined(own.commit, their.commit, new.commit)
        if new.branch:
            assert new.references[new.branch] == new.commit
            for state in (own, their):
                value = state.references.get(new.branch, new.commit) or ""
                if value not in (base.references.get(new.branch), their.commit):
                    assert self.reaches(new.commit, value) or value in self.kept(new)

    def check_joined(self, own: str, their: str, new: str) -> None:
        if self.reaches(own, their):
            assert new == own
        elif self.reaches(their, own):
            assert new == their
        elif new == own:
            assert self.said
            self.seen["open merge"] += 1
        else:
            parents = git(self.child, "show", "--no-patch", "--format=%P", new).split()
            assert parents == [own, their]
            self.seen["merge"] += 1

    def check_reference(self, name: str, base: State, own: State, their: State, new: State) -> None:
        old, one, two, now = (state.references.get(name) for state in (base, own, their, new))
        if two in (old, one):
            assert now == one
        elif one is None and self.is_refused(name, new):
            assert now is None and self.said and two in self.kept(new)
            self.seen["name taken"] += 1
        elif one in (old, None):
            assert now == two
        elif two is None:
            assert now == one
        elif name.startswith("refs/heads/"):
            assert one and now
            self.check_joined(one, two, now)
        elif name.startswith("refs/notes/"):
            assert one and self.reaches(now, one)
            assert self.reaches(now, two) or two in self.kept(new)
        elif name.startswith("refs/remotes/"):
            assert now in (one, two)
        else:
            assert now == one and two in self.kept(new)

    def is_refused(self, name: str, new: State) -> bool:
        """Whether a reference of the view stands in the way of this one."""
        return any(
            f"{a}/".startswith(f"{b}/")
            for each in new.references
            if each != name
            for a, b in ((name, each), (each, name))
        )

    def kept(self, new: State) -> set[str]:
        return {value for name, value in new.references.items() if name.startswith(KEPT)}

    def check_kept(self, own: State, new: State) -> None:
        """Only commits that somebody still has to merge have such a name."""
        for name, value in new.references.items():
            if name.startswith(KEPT):
                first = "refs/" + name.removeprefix(KEPT).split("/", 1)[1]
                # The tag of the parent says something else, also when that of the view leads to it
                if first.startswith("refs/tags/") and own.references.get(name) != value:
                    continue
                now = new.commit if first == "refs/HEAD" else new.references.get(first)
                assert not self.reaches(now, value), name

    def check_file(
        self, path: str, base: State, own: State, their: State, new: State, with_git: bool
    ) -> None:
        old, one, two, now = (state.here.get(path) for state in (base, own, their, new))
        committed = [state.files.get(path) for state in (own, their, new)]
        is_committed = [one, two] == committed[:2]
        if is_committed and now == committed[2]:
            return
        # The daemon alone decides between a file and a link
        kinds = {entry[0] == "120000" for entry in committed if entry}
        # The answer does not name the repository when git left it as it was in the view
        assert not (is_committed and with_git) or len(kinds) > 1, path
        if one == old or two in (old, one):
            assert now == (two if one == old else one), path

    def check_staged(self, path: str, base: State, own: State, their: State, new: State) -> None:
        states = [state.staged or {} for state in (base, own, their, new)]
        old, one, two, now = (state.get(path) for state in states)
        if one == own.files.get(path) and two == their.files.get(path):
            assert now == new.files.get(path), path
        elif one == old or two in (old, one):
            assert now == (two if one == old else one), path

    def settings(self, base: State, own: State, their: State) -> dict[str, list[str]]:
        found = dict[str, list[str]]()
        for key in own.settings | their.settings:
            old, one, two = (state.settings.get(key) for state in (base, own, their))
            value = two if one == old else one
            if value:
                found[key] = value
        return found

    def stashes(self, base: State, own: State, their: State) -> list[str]:
        one, two = (
            [each for each in state.stashes if each not in base.stashes] for state in (own, their)
        )
        left = [each for each in base.stashes if each in own.stashes and each in their.stashes]
        return one + [each for each in two if each not in one] + left


@pytest.mark.parametrize("seed", range(6))
def test_random_histories(daemon: Daemon, seed: int) -> None:
    history = History(daemon, seed)
    for _ in range(5):
        history.coders["main"].work(history.random.randrange(8))
        history.coders["child"].work(history.random.randrange(8))
        history.rebase()
        if history.random.random() < 0.5:
            history.merge()
    print(dict(history.seen))
