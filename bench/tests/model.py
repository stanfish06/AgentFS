"""What a rebase or a merge has to give, worked out from the files alone.

Every file carries a mark, so the model knows which is which in all views. The daemon has to
find that out from inode numbers and its lists of changes.
"""

import hashlib
import subprocess
from collections import defaultdict
from collections.abc import Callable
from itertools import product
from pathlib import Path, PurePosixPath
from tempfile import TemporaryDirectory
from typing import Any, NamedTuple

from .daemon import Daemon, Refused, refused
from .lists import check, entry, read_changes
from .work import Marker, Tree, is_text, look, look_at, mark_of, without_inodes


class Known(NamedTuple):
    """A file as the model sees it: without its path and inode number."""

    # The name of its folder in the model, and its own name there
    moved: tuple[str, str]
    content: tuple[str, str]
    attributes: tuple[object, ...]


# By the name that the model has for each
Files = dict[str, Known]
# By path: the mark of each file, or its name in the model
Marks = dict[str, str]
# Makes one content out of the common start and those of both sides. All are digests.
Step = Callable[[str, str, str], str | None]


class Outcome(NamedTuple):
    """What two sides become together."""

    base: Files
    own: Files
    their: Files
    result: Files
    clashes: dict[str, set[str]]
    # Something in it is neither as in `own` nor as in `their`
    is_mixed: bool


class Unclear(Exception):
    """The daemon follows a file that has another mark now, or takes one mark for two files."""


def marks_in(folder: Path, tree: Tree) -> Marks:
    return {path: mark_of(folder / path) for path in tree}


def identify(tree: Tree, names: Marks) -> Files:
    found = Files()
    for path, file in tree.items():
        above = PurePosixPath(path)
        place = (names.get(str(above.parent), "."), above.name)
        found[names[path]] = Known(place, (file.kind, file.content), file.attributes)
    assert len(found) == len(tree), "one name for two files"
    return found


def follow(base: Files, way: list[Files]) -> Files:
    """The last state of a side, after each state that was saved on the way.

    A new file in the place of a deleted one is the same file for the daemon, as when an editor
    saves. One that was deleted and comes back is a new file.
    """
    before, seen = base, set(base)
    first = {file.moved: name for name, file in base.items()}
    latest = first.copy()
    for files in way:
        for name in files.keys() - base.keys():
            there = {first.get(files[name].moved, name)}
            if name not in before:
                there.add(latest.get(files[name].moved, name))
            if not there <= files.keys() or name in seen - before.keys():
                raise Unclear
        before = files
        latest |= {file.moved: name for name, file in files.items()}
        seen |= files.keys()
    return before


def combine(
    base: Files, own: Files, their: Files, step: Step | None
) -> tuple[Files, dict[str, set[str]]]:
    """Every property by itself: what one side changed wins. Where both did, the merge step
    gives the content, or else it is a clash and `own` wins."""
    result, clashes = Files(), defaultdict[str, set[str]](set)
    for name in base.keys() | own.keys() | their.keys():
        old, one, two = base.get(name), own.get(name), their.get(name)
        if not old:
            new = one or two
            assert new and not (one and two), "new on both sides"
            result[name] = new
        elif one and two:
            contents = {file.content for file in (old, one, two)}
            if step and len(contents) == 3 and {kind for kind, _ in contents} == {"file"}:
                made = step(old.content[1], one.content[1], two.content[1])
                if made:
                    one, two = (side._replace(content=("file", made)) for side in (one, two))
            values = []
            for part, x, y, z in zip(Known._fields, old, one, two, strict=True):
                if y not in (x, z) and x != z:
                    clashes[name].add(part)
                values.append(z if x == y else y)
            result[name] = Known._make(values)
        elif (left := one or two) and (left.moved, left.content) != (old.moved, old.content):
            clashes[name].add("deleted_by_their" if one else "deleted_by_own")
            if one:
                result[name] = one
    return result, clashes


def fit_together(
    base: Files, own: Files, their: Files, result: Files, clashes: dict[str, set[str]]
) -> tuple[Files, dict[str, set[str]], bool]:
    """A folder stays when something is in it. Two with one name become one, unless the branch
    has both of them."""
    own, their, instead, is_mixed = own.copy(), their.copy(), dict[str, str](), False

    def place(file: Known) -> tuple[str, str]:
        above, name = file.moved
        while above in instead:
            above = instead[above]
        return above, name

    while True:
        result = {name: file._replace(moved=place(file)) for name, file in result.items()}
        missing = {file.moved[0] for file in result.values()} - result.keys() - {"."}
        if missing:
            result |= {name: own.get(name) or their[name] for name in missing}
            is_mixed = True
            continue
        places = defaultdict[tuple[str, str], list[str]](list)
        for name, file in result.items():
            if file.content[0] == "folder":
                places[file.moved].append(name)
        pairs = [sorted(names, key=lambda name: name not in own) for names in places.values()]
        pair = next((pair for pair in pairs if len(pair) > 1 and pair[1] not in own), None)
        if not pair:
            break
        keep, gone = pair[:2]
        clashes.get(gone, set()).discard("deleted_by_own")
        if keep in their:
            is_mixed = True
        else:
            # The parent has it as well now, and the model takes the name from there
            clashes.get(keep, set()).discard("deleted_by_their")
            values = [files[keep].attributes if keep in files else None for files in (base, own)]
            new = their[gone].attributes
            if values[1] not in (values[0], new) and new != values[0]:
                clashes.setdefault(keep, set()).add("attributes")
            attributes = new if values[1] == values[0] else values[1]
            assert attributes
            result[gone] = result[keep]._replace(attributes=attributes)
            their[keep], own[gone] = their[gone], own[keep]
            keep, gone = gone, keep
        instead[gone] = keep
        del result[gone]

    for name, reasons in clashes.items():
        if "moved" in reasons and place(own[name]) == place(their[name]):
            reasons.remove("moved")
    clashes = {name: reasons for name, reasons in clashes.items() if reasons}
    for name, file in result.items():
        sides = [files[name] for files in (own, their) if name in files]
        is_mixed |= file not in [each._replace(moved=place(each)) for each in sides]
    return result, clashes, is_mixed or clashes != {} or not fits(result)


def fits(files: Files) -> bool:
    """Whether no path is used twice and no folder is in itself."""
    if len({file.moved for file in files.values()}) < len(files):
        return False
    for name in files:
        seen, at = set[str](), name
        while at != ".":
            if at in seen or at not in files:
                return False
            seen.add(at)
            at = files[at].moved[0]
    return True


class Family:
    """Views with random work in them, and the states that they had.

    A mark is never used twice in a view. In the model, a file has the mark that it has in the
    parent, or its own mark after the word "own" when the parent does not have it.
    """

    def __init__(self, daemon: Daemon, seed: int) -> None:
        self.daemon = daemon
        daemon.call("create")
        self.names = list[str]()
        self.workers = {"main": Marker(daemon.view(), seed, self.names)}
        self.random = self.workers["main"].random
        self.trees, self.marks = dict[str, Tree](), dict[str, Marks]()
        # By digest
        self.texts = dict[str, bytes]()
        # Per view: its parent, the checkpoint it goes on from, its marks for those of its
        # parent, and all marks it ever had
        self.parents = dict[str, str]()
        self.starts = {"main": 1}
        self.origins = dict[str, dict[str, str]]()
        self.known = defaultdict[str, set[str]](set)
        # How many rebases and merges ended in which way
        self.seen = defaultdict[str, int](int)

    def tree(self, checkpoint: str) -> Tree:
        if checkpoint not in self.trees:
            folder = self.daemon.saved(checkpoint)
            tree = self.trees[checkpoint] = look(folder)
            self.marks[checkpoint] = marks_in(folder, tree)
            for path, file in tree.items():
                if file.kind == "file" and file.content not in self.texts:
                    content = (folder / path).read_bytes()
                    if is_text(content):
                        self.texts[file.content] = content
        return self.trees[checkpoint]

    def merge_lines(self, base: str, own: str, their: str) -> str | None:
        """What git makes of a text, if it finds no conflict."""
        versions = {"own": own, "base": base, "their": their}
        if not all(digest in self.texts for digest in versions.values()):
            return None
        with TemporaryDirectory() as folder:
            for name, digest in versions.items():
                (Path(folder) / name).write_bytes(self.texts[digest])
            command = ["git", "merge-file", "--stdout", "--quiet", *versions]
            done = subprocess.run(command, cwd=folder, capture_output=True, check=False)
        return None if done.returncode else hashlib.sha256(done.stdout).hexdigest()

    def way(self, first: str, last: str) -> list[str]:
        """All checkpoints of a view from one to another."""
        view, start = first.split("@")
        numbers = range(int(start), int(last.split("@")[1]) + 1)
        found = [f"{view}@{number}" for number in numbers]
        # Requests that changed nothing leave gaps
        return [each for each in found if each in self.trees or self.daemon.saved(each).exists()]

    def files(self, checkpoint: str, origins: dict[str, str] | None = None) -> Files:
        """A state of a view, with its own marks or with those of its parent."""
        tree, marks = self.tree(checkpoint), self.marks[checkpoint]
        if origins is not None:
            marks = {path: origins.get(mark, f"own {mark}") for path, mark in marks.items()}
        return identify(tree, marks)

    def branch(self, parent: str, name: str) -> None:
        base = self.daemon.call("branch", **{"from": parent}, view=name)["base"]
        self.workers[parent].checkpoint()
        worker = Marker(self.daemon.view(name), self.random.randrange(10**9), self.names)
        worker.used |= self.workers[parent].used
        self.workers[name], self.parents[name], self.starts[name] = worker, parent, 1
        self.tree(base)
        self.known[name] = set(self.marks[base].values())
        self.origins[name] = {mark: mark for mark in self.known[name]}

    def save(self, view: str) -> str:
        self.workers[view].checkpoint()
        return self.daemon.call("checkpoint", view=view)["checkpoint"]

    def base(self, view: str) -> str:
        return next(each["base"] for each in self.daemon.call("views") if each["view"] == view)

    def has_saved(self, view: str) -> bool:
        return self.daemon.call("checkpoints", view=view) != []

    def newest(self, view: str) -> str:
        return self.daemon.call("checkpoints", view=view)[-1]["checkpoint"]

    def rebase(self, view: str, onto: str | None = None) -> None:
        above = [onto or self.parents[view]]
        while above[-1] in self.parents:
            above.append(self.parents[above[-1]])
        if view in above:
            assert (
                refused(lambda: self.daemon.call("rebase", view=view, onto=onto)) == "InvalidParent"
            )
            self.seen["refused"] += 1
            return
        base, target = self.base(view), self.newest(above[0])
        if above[0] != self.parents[view]:
            # Both can go back to a state further up
            base = self.daemon.call("diff", view=view, **{"with": target})["start"]
        own = look(self.daemon.view(view))
        answer = self.daemon.call("rebase", view=view, onto=onto)
        assert answer["base"] == target == self.base(view)
        if target == base:
            assert answer["checkpoint"] is None
            self.seen["nothing to take in"] += 1
            return
        after = answer["checkpoint"]
        before = f"{view}@{int(after.split('@')[1]) - 1}"
        assert self.tree(before) == own and self.tree(after) == look(self.daemon.view(view))

        same, earlier = self.check_lists(target, before, after, answer["files"])
        self.check_conflicts((base, before, target), after, answer)
        if above[0] == self.parents[view]:
            end = self.check_result(base, target, before, after, same, answer["conflicts"])
        else:
            # The rebases that follow compare every file again
            self.parents[view], end = above[0], "new parent"
        self.seen[end] += 1
        if answer["conflicts"]:
            assert refused(lambda: self.daemon.call("rebase", view=view)) == "OpenConflicts"
            self.daemon.call("resolve", view=view)
        self.workers[view].checkpoint()
        self.workers[view].used |= self.workers[above[0]].used
        self.take_in(view, before, after, same, earlier)

    def check_lists(
        self, target: str, before: str, after: str, files: dict[str, int]
    ) -> tuple[Marks, Marks]:
        """What the daemon says it changed, and what it says the branch changed itself.

        By path in the branch, returns the marks in the parent and the marks before the rebase.
        """
        header, changes = entry(self.daemon, after)
        assert header["from"] == before and header["files"] == files
        kept = check(self.tree(before), self.tree(after), changes)
        earlier = {now: self.marks[before][path] for path, now in kept.items()}
        found = self.daemon.call("diff", view=after, **{"with": target})
        assert found["start"] == target and found["their"] == [] and found["both"] == []
        own = read_changes(found["own"])
        places = check(self.tree(target), self.tree(after), own, exact=True)
        return {now: self.marks[target][path] for path, now in places.items()}, earlier

    def check_conflicts(self, checkpoints: tuple[str, str, str], after: str, answer: Any) -> None:
        """The three versions of each file are there, and nothing that a side wrote is lost."""
        base, own, their = (
            {file.content for file in self.tree(each).values() if file.kind == "file"}
            for each in checkpoints
        )
        there = {file.content for file in self.tree(after).values()}
        texts = [each & self.texts.keys() for each in (base, own, their)]
        for conflict in answer["conflicts"]:
            versions = {each.name: look_at(each) for each in Path(conflict["folder"]).iterdir()}
            assert ("merged" in versions) == conflict["merged"]
            for side, checkpoint in zip(("base", "own", "their"), checkpoints, strict=True):
                path = conflict[side]
                if path is None or conflict["kind"] == "folder":
                    assert side not in versions
                else:
                    assert versions[side][1:] == self.tree(checkpoint)[path][1:]
            if "their" in versions:
                their.discard(versions["their"].content)
            elif conflict["own"] is None:
                # What is in a new folder that found no place is reported with the folder
                left_out = PurePosixPath(conflict["their"])
                their -= {
                    file.content
                    for path, file in self.tree(checkpoints[2]).items()
                    if PurePosixPath(path).is_relative_to(left_out)
                }
        # Any other version that is gone is part of a merged file
        for lost in own - base - there:
            assert any(
                self.merge_lines(b, lost, t) in there for b, t in product(texts[0], texts[2])
            )
        for lost in their - base - there:
            assert any(
                self.merge_lines(b, o, lost) in there for b, o in product(texts[0], texts[1])
            )
        self.seen["files merged"] += len(answer["merged"])

    def work_out(
        self, base: str, target: str, before: str, step: Step | None = None
    ) -> Outcome | None:
        """What a view and its parent become. None when the model cannot tell."""
        view = before.split("@")[0]
        old = self.files(base)
        try:
            way = self.way(f"{view}@{self.starts[view]}", before)
            own = follow(old, [self.files(each, self.origins[view]) for each in way])
            their = follow(old, [self.files(each) for each in self.way(base, target)])
        except Unclear:
            return None
        together = fit_together(old, own, their, *combine(old, own, their, step))
        return Outcome(old, own, their, *together)

    def check_result(
        self, base: str, target: str, before: str, after: str, same: Marks, conflicts: Any
    ) -> str:
        outcome = self.work_out(base, target, before, self.merge_lines)
        if not outcome:
            return "unclear"
        _, _, their, expected, clashes, _ = outcome
        if not fits(expected):
            assert conflicts or not clashes
            return "does not fit together"
        origins = self.origins[after.split("@")[0]]

        # What the parent does not have any more is a file of the branch now
        renamed = {
            origins[mark]: f"own {mark}"
            for mark in self.marks[before].values()
            if mark in origins and origins[mark] not in their
        }
        expected = {
            renamed.get(name, name): file._replace(
                moved=(renamed.get(file.moved[0], file.moved[0]), file.moved[1])
            )
            for name, file in expected.items()
        }
        names = {path: f"own {mark}" for path, mark in self.marks[after].items()}
        for path, mark in same.items():
            # In the place of a deleted file of the parent, one of the branch counts as that file
            instead = expected.get(names[path])
            if mark in expected or not instead or instead.moved != their[mark].moved:
                names[path] = mark
        assert identify(self.tree(after), names) == expected

        reported = {}
        for conflict in conflicts:
            path = conflict["own"]
            if path is None:
                name = self.marks[base][conflict["base"]]
            else:
                mark = self.marks[before][path]
                name = origins.get(mark, f"own {mark}")
            reported[name] = set(conflict["reasons"])
        assert reported == clashes
        return "with conflicts" if clashes else "without conflicts"

    def take_in(self, view: str, before: str, after: str, same: Marks, earlier: Marks) -> None:
        """From here on, the view goes back to a new state of its parent."""
        again = self.settle_marks(view, before, after, earlier)
        self.origins[view] = {self.marks[after][path]: mark for path, mark in same.items()}
        self.starts[view] = int(after.split("@")[1])
        if again:
            self.save(view)

    def settle_marks(self, view: str, before: str, after: str, earlier: Marks) -> bool:
        """Files keep the marks that they had in this view. Those that came get new ones when
        the view had other files with their marks."""
        marks, known = self.marks[after], self.known[view]
        for checkpoint in self.way(f"{view}@{self.starts[view]}", before):
            self.tree(checkpoint)
            known.update(self.marks[checkpoint].values())
        new = dict[str, str | None]()
        for path, mark in marks.items():
            if path in earlier and earlier[path] != mark:
                new[path] = earlier[path]
            elif path not in earlier and mark in known:
                new[path] = None
        for path, old in new.items():
            mark = self.workers[view].mark(self.daemon.view(view) / path, old)
            # A link with another target is a new file for the daemon, and the old one is gone
            is_link = self.tree(after)[path].kind == "link"
            marks[path] = Marker.new_mark() if is_link else mark
        known.update(marks.values())
        return new != {}

    def merge(self, view: str, strict: bool = False) -> bool:
        """Returns whether the parent has the changes of the view now."""
        parent, base = self.parents[view], self.base(view)
        states = {name: look(self.daemon.view(name)) for name in (view, parent)}
        try:
            answer = self.daemon.call("merge", view=view, strict=strict)
        except Refused as error:
            assert str(error) == "RebaseFirst"
            answer = None
        if not answer or not answer["checkpoint"]:
            # Neither side has changed
            assert states == {name: look(self.daemon.view(name)) for name in states}
            assert self.base(view) == base
            outcome = self.work_out(base, self.save(parent), self.save(view))
            if outcome and answer:
                assert outcome.result == outcome.their
            elif outcome:
                assert outcome.is_mixed or (strict and outcome.result != outcome.own)
            end = "nothing to merge" if answer else "rebase first"
            self.seen[end if outcome else f"{end}, unclear"] += 1
            return answer is not None

        new = answer["checkpoint"]
        header, changes = entry(self.daemon, new)
        old, before = header["from"], header["with"]
        assert (header["op"], header["files"]) == ("merge", answer["files"])
        assert self.tree(old) == states[parent] and self.tree(before) == states[view]
        assert self.tree(new) == look(self.daemon.view(parent))
        after = self.newest(view)
        assert self.tree(after) == look(self.daemon.view(view))
        assert without_inodes(self.tree(new)) == without_inodes(self.tree(after))
        assert self.base(view) == new
        found = self.daemon.call("diff", view=view, **{"with": new})
        assert found == {"start": new, "own": [], "their": [], "both": []}

        kept = check(self.tree(old), self.tree(new), changes)
        earlier = {now: self.marks[old][path] for path, now in kept.items()}
        outcome = self.work_out(base, old, before)
        if outcome:
            assert not outcome.is_mixed and not (strict and outcome.result != outcome.own)
            marks = {path: f"own {mark}" for path, mark in self.marks[new].items()} | earlier
            assert identify(self.tree(new), marks) == outcome.result
        self.seen["merged" if outcome else "merged, unclear"] += 1

        self.workers[parent].checkpoint()
        self.workers[parent].used |= self.workers[view].used
        again = self.settle_marks(parent, old, new, earlier)
        self.workers[view].checkpoint()
        self.workers[view].used |= self.workers[parent].used
        if after == before:
            assert answer["taken_in"] == {"added": 0, "changed": 0, "moved": 0, "deleted": 0}
            earlier = self.marks[before]
        else:
            header, changes = entry(self.daemon, after)
            assert (header["op"], header["from"], header["with"]) == ("rebase", before, new)
            assert header["files"] == answer["taken_in"]
            kept = check(self.tree(before), self.tree(after), changes)
            earlier = {now: self.marks[before][path] for path, now in kept.items()}
            self.seen["with changes of the parent"] += 1
        self.take_in(view, before, after, self.marks[new], earlier)
        if again:
            self.save(parent)
        return True
