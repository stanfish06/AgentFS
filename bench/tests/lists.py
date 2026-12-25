"""Reads the lists of changes that the daemon makes and checks them against the files."""

import json
import os
from pathlib import PurePosixPath
from typing import Any

from .daemon import Daemon
from .work import Tree, look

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
) -> dict[str, str]:
    """The changes turn `old` into `new`. Returns where every old path is now, if not gone.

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
    if one_step:
        # A file with one name that is still there was moved, not deleted and added
        single = {file.inode for file in old.values()} & {file.inode for file in new.values()}
        names = [file.inode for file in [*old.values(), *new.values()]]
        for path, file in old.items():
            if file.inode in single and names.count(file.inode) == 2:
                assert new[places[path]].inode == file.inode, f"{path} was moved"
    return places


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
