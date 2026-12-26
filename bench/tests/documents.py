"""Random documents with named values, work of two sides on them, and what a merge by keys has
to make of it (D13).

The model merges values and comments. It never sees the text, so it can judge what the program
makes of the text."""

import itertools
import json
import random
import re
import tomllib
from collections.abc import Callable, Iterator
from dataclasses import dataclass, field

import yaml

type Scalar = str | int | float | None
type Value = Scalar | dict[str, Entry] | list[Entry]
# The same without comments, as a parser reads it
type Plain = Scalar | dict[str, Plain] | list[Plain]


@dataclass
class Entry:
    value: Value
    # Comments on the lines before it
    before: tuple[str, ...] = ()
    # Comment at the end of its line
    after: str = ""


@dataclass
class Unsure(Entry):
    """Stands for items of a list that both sides changed at the same place. A program that sees
    only the text cannot always tell which new item is for which old one."""

    value: Value = None
    base: list[Entry] = field(default_factory=list)
    own: list[Entry] = field(default_factory=list)
    their: list[Entry] = field(default_factory=list)


@dataclass
class Numbered(Unsure):
    """Stands for a whole list with ids, when a side gave them to other items and also changed
    some of these."""


class Table(dict[str, Entry]):
    """A table of TOML with a header of its own"""


class Space(dict[str, Entry]):
    """A table of TOML that is only a part of other headers. Without these it is not there."""


class Dotted(Space):
    """The same for keys such as `a.b`"""


class Tables(list[Entry]):
    """A list of tables with headers. Without any it is not there."""


class Block(dict[str, Entry]):
    """A map of YAML without brackets"""


class BlockList(list[Entry]):
    """A list of YAML without brackets"""


def plain(value: Value) -> Plain:
    if isinstance(value, dict):
        return {name: plain(entry.value) for name, entry in value.items()}
    if isinstance(value, list):
        return [plain(entry.value) for entry in value]
    return value


def walk(value: Value) -> Iterator[Entry]:
    if isinstance(value, dict | list):
        for entry in value.values() if isinstance(value, dict) else value:
            yield entry
            yield from walk(entry.value)


# --- random documents ---

ODD_NAMES = [
    "a b",
    "x.y",
    "é",
    "7",
    "true",
    'quo"te',
    "a/b",
    "#x",
    "- y",
    "back\\slash",
    "tab\t",
    "a: b",
]
ODD_TEXTS = [
    "",
    " ",
    "// no comment",
    "# no comment",
    'say "hi"',
    "it's",
    "a: b",
    "[x]",
    "{",
    "é\n",
    "null",
    "1",
]


class Author:
    """Makes up documents and changes them. Everything it makes up is new."""

    def __init__(self, seed: int, has_comments: bool) -> None:
        self.random, self.has_comments = random.Random(seed), has_comments
        # 0 and 1 would be the same as False and True
        self.made = itertools.count(2)

    def document(self) -> dict[str, Entry]:
        return self.map(0, self.random.randrange(1, 12))

    def map(self, depth: int, size: int) -> dict[str, Entry]:
        return {self.name(): self.entry(self.value(depth + 1)) for _ in range(size)}

    def name(self) -> str:
        if self.random.random() < 0.1:
            return self.random.choice(ODD_NAMES)
        return f"k{self.random.randrange(40)}"

    def value(self, depth: int) -> Value:
        roll = self.random.random()
        if depth < 4 and roll < 0.3:
            return self.map(depth, self.random.randrange(5))
        if depth < 4 and roll < 0.5:
            kinds = [
                self.scalar_item,
                self.item_with_id,
                self.item_without_id,
                self.item_with_one_key,
            ]
            item = self.random.choice(kinds)
            return [self.entry(item(depth)) for _ in range(self.random.randrange(6))]
        return self.scalar()

    def scalar(self) -> Scalar:
        pick = self.random.randrange(8)
        if pick == 0:
            return self.random.choice([True, False])
        if pick == 1:
            return self.random.choice(ODD_TEXTS)
        return [next(self.made), next(self.made) + 0.5, f"text {next(self.made)}"][pick % 3]

    def scalar_item(self, _: int = 0) -> Value:
        """No two are the same."""
        return self.random.choice([next(self.made), f"item {next(self.made)}"])

    def item_with_id(self, depth: int) -> Value:
        return {"id": Entry(next(self.made))} | self.map(depth, 2)

    def item_without_id(self, _: int = 0) -> Value:
        names = self.random.sample(range(40), 4)
        return {f"k{number}": Entry(f"part {next(self.made)}") for number in names}

    def item_with_one_key(self, _: int = 0) -> Value:
        return {"job": Entry(self.item_without_id())}

    def entry(self, value: Value) -> Entry:
        before, after = (), ""
        if self.has_comments and self.random.random() < 0.15:
            before = tuple(self.note() for _ in range(self.random.randrange(1, 3)))
        if self.has_comments and self.random.random() < 0.1 and not isinstance(value, dict | list):
            after = self.note()
        return Entry(value, before, after)

    def note(self) -> str:
        return f"note {next(self.made)}"

    def change(self, document: dict[str, Entry]) -> None:
        """Do one thing to a document."""
        places = [document, *(each.value for each in walk(document))]
        place = self.random.choice([each for each in places if isinstance(each, dict | list)])
        if isinstance(place, dict):
            self.change_map(place)
        else:
            self.change_list(place)

    def change_map(self, place: dict[str, Entry]) -> None:
        # Without these an item would be another one, or the same as others
        names = [name for name in place if name not in ("id", "job")]
        roll = self.random.random()
        if roll < 0.35 or not names:
            # Put it anywhere
            rest = list(place.items())
            place.clear()
            at = self.random.randrange(len(rest) + 1)
            if rest and rest[0][0] == "id":
                at = max(at, 1)
            name = self.name()
            place.update(rest[:at])
            place.setdefault(name, self.entry(self.value(3)))
            for other, entry in rest[at:]:
                place.setdefault(other, entry)
            return
        name = self.random.choice(names)
        if roll < 0.5:
            del place[name]
        elif roll < 0.65 and self.has_comments:
            self.change_comment(place[name])
        else:
            place[name].value = self.value(3)
            if isinstance(place[name].value, dict | list):
                place[name].after = ""

    def change_comment(self, entry: Entry) -> None:
        roll = self.random.random()
        if roll < 0.2:
            entry.before = ()
        elif roll < 0.7:
            entry.before = (*entry.before, self.note())
        elif not isinstance(entry.value, dict | list):
            entry.after = "" if entry.after and roll < 0.8 else self.note()

    def change_list(self, place: list[Entry]) -> None:
        roll = self.random.random()
        if place and roll < 0.3:
            del place[self.random.randrange(len(place))]
            return
        like = place[0].value if place else None
        if isinstance(like, dict) and "id" in like and roll > 0.8:
            self.number_again(place)
            return
        if not isinstance(like, dict):
            new = self.scalar_item()
        elif "id" in like:
            new = self.item_with_id(3)
        else:
            new = self.item_with_one_key() if "job" in like else self.item_without_id()
        if place and roll < 0.6:
            self.random.choice(place).value = new
        else:
            place.insert(self.random.randrange(len(place) + 1), self.entry(new))

    def number_again(self, place: list[Entry]) -> None:
        """Put an item in or take one out. The ids stay in their order, so others get them."""
        ids = [entry.value["id"] for entry in place if isinstance(entry.value, dict)]
        if self.random.random() < 0.5:
            place.insert(self.random.randrange(len(place) + 1), self.entry(self.item_with_id(3)))
            ids.append(Entry(next(self.made)))
        else:
            del place[self.random.randrange(len(place))]
        for entry, number in zip(place, ids, strict=False):
            if isinstance(entry.value, dict):
                entry.value["id"] = number


# --- the merge ---


class Model:
    """Merges three versions of a document. Where both sides changed the same, the own version
    stays."""

    def __init__(self) -> None:
        # Names that lead to each place that both changed, up to the first list
        self.clashes: list[list[str]] = []
        self.is_unsure = False

    def merge(self, base: Value, own: Value, their: Value, path: list[str]) -> Value:
        if own == their or their == base:
            return own
        if own == base:
            return their
        if base is None and isinstance(own, dict) and isinstance(their, dict):
            # Like two new maps
            base = {}
        if isinstance(base, dict) and isinstance(own, dict) and isinstance(their, dict):
            return type(own)(self.merge_maps(base, own, their, path))
        if isinstance(base, list) and isinstance(own, list) and isinstance(their, list):
            return type(own)(self.merge_lists(base, own, their, path))
        self.clashes.append(path)
        return own

    def merge_maps(
        self,
        base: dict[str, Entry],
        own: dict[str, Entry],
        their: dict[str, Entry],
        path: list[str],
    ) -> dict[str, Entry]:
        merged = {}
        for name in base | own | their:
            versions = base.get(name), own.get(name), their.get(name)
            entry = self.merge_entry(*versions, [*path, name])
            if entry:
                merged[name] = entry
        return merged

    def merge_entry(
        self, base: Entry | None, own: Entry | None, their: Entry | None, path: list[str]
    ) -> Entry | None:
        if own == their or their == base:
            return own
        if own == base:
            return their
        kinds = {type(each.value) for each in (base, own, their) if each}
        if kinds in ({Space}, {Dotted}):
            # Only the tables in it can be deleted
            nothing = Entry(kinds.pop()())
            own, their = own or nothing, their or nothing
        # A new table has nothing in common with what was there before
        is_new = own and base and form_of(own) not in (object, form_of(base))
        if not own or not their or form_of(own) != form_of(their) or is_new:
            self.clashes.append(path)
            return own
        has_start = base or (isinstance(own.value, dict) and isinstance(their.value, dict))
        # Two new maps are like changes of an empty one
        base = base or Entry({})
        if has_start or own.value == their.value:
            value = self.merge(base.value, own.value, their.value, path)
        else:
            self.clashes.append(path)
            value = own.value
        if isinstance(value, Space | Tables) and not value:
            return None
        return Entry(
            value,
            self.merge_comments(base.before, own.before, their.before, path),
            self.merge_comments(base.after, own.after, their.after, path),
        )

    def merge_comments[T: (str, tuple[str, ...])](
        self, base: T, own: T, their: T, path: list[str]
    ) -> T:
        if own in (base, their):
            return their
        if their != base:
            self.clashes.append(path)
        return own

    def merge_lists(
        self, base: list[Entry], own: list[Entry], their: list[Entry], path: list[str]
    ) -> list[Entry]:
        ids = [by_id(version) for version in (base, own, their)]
        if ids[0] is not None and ids[1] is not None and ids[2] is not None:
            if has_other_ids(base, own) or has_other_ids(base, their):
                return self.merge_numbered(base, own, their, [*path, "[id]"])
            merged = self.merge_maps(ids[0], ids[1], ids[2], [*path, "[id]"])
            return list(merged.values())
        merged = []
        for parts in split(base, own, their):
            if isinstance(parts, tuple):
                entry = self.merge_entry(*parts, [*path, "[]"])
                merged += [entry] if entry else []
            elif parts.own == parts.base or parts.own == parts.their:
                merged += parts.their
            elif parts.their == parts.base:
                merged += parts.own
            elif len(parts.base) == 1 and len(parts.own) <= 1 and len(parts.their) <= 1:
                merged += self.merge_item(parts, [*path, "[]"])
            else:
                # New items at one place all come in
                self.is_unsure |= bool(parts.base)
                merged.append(parts)
        return merged

    def merge_numbered(
        self, base: list[Entry], own: list[Entry], their: list[Entry], path: list[str]
    ) -> list[Entry]:
        """Merge lists where a side gave the ids to other items."""
        own_names, their_names = name_items(base, own), name_items(base, their)
        start = {str(n): item for n, item in enumerate(base)}
        if own_names is not None and their_names is not None:
            own_new, their_new = set(own_names) - set(start), set(their_names) - set(start)
            is_replaced = set(start) - set(own_names) - set(their_names) and own_new | their_new
            if not own_new & their_new and not is_replaced:
                versions = (
                    dict(zip(own_names, own, strict=True)),
                    dict(zip(their_names, their, strict=True)),
                )
                merged = list(self.merge_maps(start, *versions, path).values())
                if len(by_id(merged) or {}) < len(merged):
                    self.clashes.append(path)
                return merged
        self.is_unsure = True
        return [Numbered(base=base, own=own, their=their)]

    def merge_item(self, parts: Unsure, path: list[str]) -> list[Entry]:
        """Merge the only item at a place, which both sides changed or deleted."""
        base, own, their = (
            parts.base[0],
            *(side[0] if side else None for side in (parts.own, parts.their)),
        )
        if any(side and not is_like(base.value, side.value) for side in (own, their)):
            if own and their and plain(own.value) == plain(their.value):
                # The same new item
                entry = self.merge_entry(None, own, their, path)
                return [entry] if entry else []
            self.clashes.append(path)
            # Both versions can be in the file then
            self.is_unsure = True
            return parts.own
        entry = self.merge_entry(base, own, their, path)
        return [entry] if entry else []


def form_of(entry: Entry) -> type:
    """What two versions need to have in common to be merged. Between brackets, all is alike."""
    kinds = (Table, Space, Tables)
    return next((kind for kind in kinds if isinstance(entry.value, kind)), object)


def is_section(entry: Entry) -> bool:
    """Whether it has headers of its own (TOML)"""
    return form_of(entry) is not object and not isinstance(entry.value, Dotted)


def is_like(old: Value, new: Value) -> bool:
    """Whether it can be a new version of the item. Half of what a map has stays."""
    if not isinstance(old, dict) or not isinstance(new, dict):
        return not isinstance(old, dict) and not isinstance(new, dict)
    return likeness(old, new) >= 0.5


def likeness(old: Value, new: Value) -> float:
    """How much of a value stays. Each entry counts the same."""
    if plain(old) == plain(new):
        return 1
    if isinstance(old, dict) and isinstance(new, dict):
        before, after = dict(parts_of(old)), dict(parts_of(new))
        pairs = [(before[name], after[name]) for name in before if name in after]
        same, most = 0, max(len(before), len(after))
    elif isinstance(old, list) and isinstance(new, list):
        # No item is there twice
        items = [[entry.value for entry in version] for version in (old, new)]
        known = [[plain(item) for item in version] for version in items]
        changed = [
            [item for item in version if plain(item) not in others]
            for version, others in zip(items, reversed(known), strict=True)
        ]
        pairs = list(zip(*changed, strict=False))
        same, most = len(old) - len(changed[0]), max(len(old), len(new))
    else:
        return 0
    return (same + sum(likeness(*pair) for pair in pairs)) / most if most else 0


def parts_of(table: dict[str, Entry], path: tuple[str, ...] = ()) -> Iterator[tuple[object, Value]]:
    """The entries of a map. A table with a header of its own is one of them."""
    for name, entry in table.items():
        here = (*path, name)
        if isinstance(entry.value, Table):
            sections = {key: each for key, each in entry.value.items() if is_section(each)}
            yield here, {k: v for k, v in entry.value.items() if k not in sections}
            yield from parts_of(sections, here)
        elif isinstance(entry.value, Space):
            yield from parts_of(entry.value, here)
        else:
            yield here, entry.value


def by_id(version: list[Entry]) -> dict[str, Entry] | None:
    found = {}
    for entry in version:
        if not isinstance(entry.value, dict) or "id" not in entry.value:
            return None
        found[str(entry.value["id"].value)] = entry
    return found


def has_other_ids(base: list[Entry], side: list[Entry]) -> bool:
    """Whether an item that is there once in both versions has another id"""
    old, new = [without_id(item) for item in base], [without_id(item) for item in side]
    old_ids, new_ids = list(by_id(base) or {}), list(by_id(side) or {})
    return any(
        rest and old.count(rest) == new.count(rest) == 1 and old_ids[n] != new_ids[new.index(rest)]
        for n, rest in enumerate(old)
    )


def without_id(item: Entry) -> Plain:
    return plain(but_id(item.value))


def but_id(value: Value) -> Value:
    assert isinstance(value, dict)
    return {name: entry for name, entry in value.items() if name != "id"}


def name_items(base: list[Entry], side: list[Entry]) -> list[str] | None:
    """The number of each item in the common start, and what it has for a new one. None when that
    is not clear, because an item can be new or another version of an old one."""
    rests = [without_id(item) for item in side]
    if not has_other_ids(base, side):
        ids = {name: n for n, name in enumerate(by_id(base) or {})}
        names = []
        for (name, item), rest in zip((by_id(side) or {}).items(), rests, strict=True):
            if name in ids and not is_like(but_id(base[ids[name]].value), but_id(item.value)):
                return None
            names.append(str(ids[name]) if name in ids else f"new {rest}")
        return names
    old = [without_id(item) for item in base]
    if any(version.count(rest) > 1 for version in (old, rests) for rest in version):
        return None
    if any(rest not in old for rest in rests) and any(rest not in rests for rest in old):
        return None
    return [str(old.index(rest)) if rest in old else f"new {rest}" for rest in rests]


def split(
    base: list[Entry], own: list[Entry], their: list[Entry]
) -> Iterator[tuple[Entry, Entry, Entry] | Unsure]:
    """The items that all three have, and what is between them. No version has an item twice."""
    left = [list(version) for version in (base, own, their)]
    for item in base:
        places = [
            next(
                (n for n, entry in enumerate(rest) if plain(entry.value) == plain(item.value)), None
            )
            for rest in left
        ]
        if None in places:
            continue
        ends = [place for place in places if place is not None]
        yield between([rest[:end] for rest, end in zip(left, ends, strict=True)])
        same = [rest[end] for rest, end in zip(left, ends, strict=True)]
        yield same[0], same[1], same[2]
        left = [rest[end + 1 :] for rest, end in zip(left, ends, strict=True)]
    yield between(left)


def between(versions: list[list[Entry]]) -> Unsure:
    return Unsure(base=versions[0], own=versions[1], their=versions[2])


def agrees(expected: Value, made: Plain) -> bool:
    """Whether a file has the values of the model."""
    if isinstance(expected, dict):
        # A list of tables without items is not there
        empty = {name: [] for name, entry in expected.items() if isinstance(entry.value, Tables)}
        return (
            isinstance(made, dict)
            and expected.keys() == (empty | made).keys()
            and all(agrees(entry.value, (empty | made)[name]) for name, entry in expected.items())
        )
    if not isinstance(expected, list):
        return type(expected) is type(made) and expected == made
    if not isinstance(made, list):
        return False
    if expected and by_id(expected) is not None:
        # The order is a matter of its own
        return len(made) == len(expected) and all(
            any(agrees(entry.value, item) for item in made) for entry in expected
        )
    rest = list(made)
    for n, entry in enumerate(expected):
        if not isinstance(entry, Unsure):
            if not rest or not agrees(entry.value, rest.pop(0)):
                return False
            continue
        after = expected[n + 1 :]
        # Two of them never follow each other
        end = next(
            (m for m, each in enumerate(rest) if after and agrees(after[0].value, each)), len(rest)
        )
        if not fits(entry, rest[:end]):
            return False
        rest = rest[end:]
    return not rest


def fits(parts: Unsure, made: list[Plain]) -> bool:
    """Whether these items can come from what both sides did at one place."""
    if isinstance(parts, Numbered):
        ids = [item["id"] for item in made if isinstance(item, dict)]
        return len(set(ids)) == len(made)
    base, own, their = (
        [plain(entry.value) for entry in version]
        for version in (parts.base, parts.own, parts.their)
    )
    if not all(in_order(made, side) for side in (own, their)) or not in_place(made, parts):
        return False
    new = [item for item in own + their if item not in base]
    gone = [item for item in new if item not in made]
    others = [item for item in made if item not in new and (item not in own or item not in their)]
    if gone or others:
        # Both can have changed the same item
        merges = [
            (versions, item)
            for versions in itertools.product(parts.base, parts.own, parts.their)
            for item in made
            if is_merge(*versions, item)
        ]
        used = [plain(entry.value) for versions, _ in merges for entry in versions]
        results = [item for _, item in merges]
        if any(item not in used for item in gone) or any(item not in results for item in others):
            return False
    return all(made.count(item) == 1 for item in made)


def is_merge(base: Entry, own: Entry, their: Entry, made: Plain) -> bool:
    if not is_like(base.value, own.value) or not is_like(base.value, their.value):
        return False
    model = Model()
    entry = model.merge_entry(base, own, their, [])
    return entry is not None and not model.clashes and agrees(entry.value, made)


def in_order(made: list[Plain], side: list[Plain]) -> bool:
    return [item for item in made if item in side] == [item for item in side if item in made]


def in_place(made: list[Plain], parts: Unsure) -> bool:
    """Whether the new items of both sides follow each other like the places they were put in."""
    own, their = (list(spots(parts.base, side)) for side in (parts.own, parts.their))
    if any(item == other for item, *_ in own for other, *_ in their):
        # The two sides can have put the same new item at different places
        return True
    for item, first, last in own:
        for other, other_first, other_last in their:
            if item not in made or other not in made:
                continue
            # At one place, those of the view come first
            is_same = first == last == other_first == other_last
            is_before = made.index(item) < made.index(other)
            if (last < other_first or is_same) and not is_before:
                return False
            if other_last < first and is_before:
                return False
    return True


def spots(base: list[Entry], side: list[Entry]) -> Iterator[tuple[Plain, float, float]]:
    """The new items, each with the numbers of the first and the last old item that it replaces.
    One that was put between two old ones has a number between theirs."""
    items = [plain(entry.value) for entry in side]
    kept = [
        (n, items.index(old)) for n, old in enumerate(plain(e.value) for e in base) if old in items
    ]
    ends = [(-1, -1), *kept, (len(base), len(side))]
    for (old, at), (next_old, next_at) in itertools.pairwise(ends):
        gone, new = range(old + 1, next_old), range(at + 1, next_at)
        first, last = (gone[0], gone[-1]) if gone else (old + 0.5, old + 0.5)
        is_in_turn = len(gone) == len(new)
        for (m, each), (n, number) in itertools.product(enumerate(gone), enumerate(new)):
            item = side[number].value
            if (
                (m != n or not is_in_turn)
                and isinstance(item, dict)
                and is_like(base[each].value, item)
            ):
                # A changed item, and the other new ones can be before or after it
                is_in_turn = False
                first, last = gone[0] - 0.5, gone[-1] + 0.5
        for n, number in enumerate(new):
            yield items[number], *((gone[n], gone[n]) if is_in_turn else (first, last))


def arrange(value: Value, made: Plain) -> Value:
    """The same in the order that a file has. All names have to be there."""
    if isinstance(value, dict) and isinstance(made, dict):
        return type(value)(
            (name, with_value(value[name], arrange(value[name].value, made[name]))) for name in made
        )
    if isinstance(value, list) and isinstance(made, list):
        items = value
        if by_id(value) is not None:
            items = [next(entry for entry in value if agrees(entry.value, item)) for item in made]
        return type(value)(
            with_value(entry, arrange(entry.value, each))
            for entry, each in zip(items, made, strict=True)
        )
    return value


def with_value(entry: Entry, value: Value) -> Entry:
    return Entry(value, entry.before, entry.after)


# --- how files look ---


@dataclass
class Style:
    """How a side writes a file"""

    step: str = "  "
    is_compact: bool = False
    # Lists of plain values are in one line
    has_short_lists: bool = True
    has_last_comma: bool = False
    is_ascii: bool = False
    has_single_quotes: bool = False
    line_end: str = "\n"
    # Only for YAML: what is before a list in a map and before the text of an item, empty lines
    # between the outermost entries, a line with dashes at the start, texts that go over several
    # lines, and quotes around all texts
    list_step: str = ""
    dash: str = "- "
    has_gaps: bool = False
    has_marker: bool = False
    has_long_texts: bool = False
    has_quotes: bool = False


@dataclass
class Notation:
    """How a format writes what is in brackets"""

    comment: str
    # With what is between it and the value
    key: Callable[[str, Style], str]
    scalar: Callable[[Scalar, Style], str]
    # Maps can have more than one line
    has_long_maps: bool = True
    # Between the brackets of a map and what is in it
    pad: str = ""


def in_brackets(
    value: Value, style: Style, notation: Notation, indent: str = "", *, is_in_line: bool = False
) -> str:
    if not isinstance(value, dict | list):
        return notation.scalar(value, style)
    start, end = "{}" if isinstance(value, dict) else "[]"
    if isinstance(value, dict):
        entries = [(notation.key(name, style), entry) for name, entry in value.items()]
    else:
        entries = [("", entry) for entry in value]
    is_in_line = is_in_line or style.is_compact or (style.has_short_lists and is_short(value))
    is_in_line |= isinstance(value, dict) and not notation.has_long_maps
    if not entries or is_in_line:
        pad = notation.pad if entries and isinstance(value, dict) else ""
        parts = [
            key + in_brackets(entry.value, style, notation, is_in_line=True)
            for key, entry in entries
        ]
        return start + pad + ", ".join(parts) + pad + end
    inner, lines = indent + style.step, [start]
    for n, (key, entry) in enumerate(entries, 1):
        lines += [f"{inner}{notation.comment} {note}" for note in entry.before]
        comma = "," if n < len(entries) or style.has_last_comma else ""
        after = f" {notation.comment} {entry.after}" if entry.after else ""
        lines.append(inner + key + in_brackets(entry.value, style, notation, inner) + comma + after)
    return "\n".join([*lines, indent + end])


def is_short(value: Value) -> bool:
    return isinstance(value, list) and not any(
        entry.before or entry.after or isinstance(entry.value, dict | list) for entry in value
    )


def quoted(value: Scalar, style: Style) -> str:
    return json.dumps(value, ensure_ascii=style.is_ascii)


# --- JSON ---


def with_null(document: dict[str, Entry], seed: int) -> dict[str, Entry]:
    """The document with null in the place of some empty maps. It depends on the name alone, so all
    versions have the same."""

    def shape(value: Value) -> Value:
        if isinstance(value, list):
            return [with_value(item, shape(item.value)) for item in value]
        if not isinstance(value, dict):
            return value
        return {
            name: with_value(
                entry, None if entry.value == {} and is_null(name) else shape(entry.value)
            )
            for name, entry in value.items()
        }

    def is_null(name: str) -> bool:
        return random.Random(f"{seed} {name}").random() < 0.5

    return {name: with_value(entry, shape(entry.value)) for name, entry in document.items()}


def json_style(author: random.Random, has_comments: bool) -> Style:
    return Style(
        step=author.choice(["  ", "    ", "\t"]),
        is_compact=not has_comments and author.random() < 0.2,
        has_short_lists=author.random() < 0.5,
        has_last_comma=has_comments and author.random() < 0.5,
        is_ascii=author.random() < 0.2,
        line_end="\r\n" if author.random() < 0.1 else "\n",
    )


IN_JSON = Notation("//", lambda name, style: quoted(name, style) + ": ", quoted)


def to_json(document: dict[str, Entry], style: Style) -> str:
    return in_brackets(document, style, IN_JSON) + "\n"


STRING = r'"(?:\\.|[^"\\])*"'


def from_json(text: str) -> Plain:
    """Read JSON with comments. A key that is there twice is an error."""
    text = re.sub(rf"({STRING})|//[^\n]*", lambda found: found[1] or "", text)
    text = re.sub(rf"({STRING})|,(?=\s*[\]}}])", lambda found: found[1] or "", text)
    return json.loads(text, object_pairs_hook=no_twice)


def no_twice(pairs: list[tuple[str, Plain]]) -> dict[str, Plain]:
    assert len({name for name, _ in pairs}) == len(pairs), "a key is there twice"
    return dict(pairs)


# --- TOML ---


# What a map can be, by what is around it
TOML_FORMS: dict[type, list[type]] = {
    Table: [Table, Table, Space, Dotted, dict],
    Space: [Table, Space],
    Dotted: [Dotted, dict],
}


def in_toml(document: dict[str, Entry], seed: int) -> dict[str, Entry]:
    """The document with one of the forms of TOML for each map and list. The form depends on the
    name alone, so all versions have the same. What it has no place for is left out."""

    def pick[T](name: str, forms: list[T]) -> T:
        return random.Random(f"{seed} {name}").choice(forms)

    def entries(value: dict[str, Entry], around: type) -> Iterator[tuple[str, Entry]]:
        for name, entry in value.items():
            shaped = shape(name, entry, around)
            if shaped:
                yield name, shaped

    def shape(name: str, entry: Entry, around: type) -> Entry | None:
        value = entry.value
        if isinstance(value, dict):
            form = pick(name, TOML_FORMS[around])
            if name == "job" and form is Space:
                # Without its texts it would be the same as others
                form = Table
            if form is dict:
                return Entry(without_notes(value), entry.before)
            table = form(entries(value, form))
            if form is Table:
                return Entry(table, entry.before)
            return Entry(table) if table else None
        has_headers = around is Space or (around is Table and pick(name, [True, False]))
        if isinstance(value, list) and has_headers and is_of_maps(value):
            items = (Entry(Table(entries(map_of(each), Table)), each.before) for each in value)
            return Entry(Tables(items)) if value else None
        if around is Space:
            return None
        if isinstance(value, list):
            notes = (Entry(without_notes(each.value), each.before, each.after) for each in value)
            return Entry(list(notes), entry.before)
        return entry

    return dict(entries(document, Table))


def is_of_maps(value: list[Entry]) -> bool:
    return all(isinstance(entry.value, dict) for entry in value)


def map_of(entry: Entry) -> dict[str, Entry]:
    assert isinstance(entry.value, dict)
    return entry.value


def without_notes(value: Value) -> Value:
    """An inline table has no place for comments."""
    if isinstance(value, dict):
        return {name: Entry(without_notes(entry.value)) for name, entry in value.items()}
    if isinstance(value, list):
        return [Entry(without_notes(entry.value)) for entry in value]
    return value


def toml_style(author: random.Random, has_comments: bool) -> Style:
    return Style(
        step=author.choice(["  ", "    ", "\t"]),
        has_short_lists=author.random() < 0.5,
        has_last_comma=author.random() < 0.5,
        is_ascii=author.random() < 0.2,
        has_single_quotes=author.random() < 0.2,
        line_end="\r\n" if author.random() < 0.1 else "\n",
    )


def toml_key(name: str, style: Style) -> str:
    return name if re.fullmatch(r"[\w-]+", name, re.ASCII) else quoted(name, style)


def toml_scalar(value: Scalar, style: Style) -> str:
    if style.has_single_quotes and isinstance(value, str) and re.fullmatch(r"[^'\n]*", value):
        return f"'{value}'"
    return quoted(value, style)


ON_TOML_LINE = Notation(
    "#",
    lambda name, style: toml_key(name, style) + " = ",
    toml_scalar,
    has_long_maps=False,
    pad=" ",
)


def to_toml(document: dict[str, Entry], style: Style) -> str:
    lines = list(toml_lines(document, [], style))
    # Only the first header has no empty line before it
    return "\n".join(lines[1:] if lines and not lines[0] else lines) + "\n"


def toml_lines(table: dict[str, Entry], path: list[str], style: Style) -> Iterator[str]:
    yield from lines_with_keys(table, "", style)
    for name, entry in table.items():
        if not is_section(entry):
            continue
        inner = [*path, toml_key(name, style)]
        if isinstance(entry.value, Space):
            yield from toml_lines(entry.value, inner, style)
            continue
        is_list = isinstance(entry.value, list)
        for each in entry.value if isinstance(entry.value, list) else [entry]:
            header = ".".join(inner)
            yield from ["", *(f"# {note}" for note in each.before)]
            yield f"[[{header}]]" if is_list else f"[{header}]"
            yield from toml_lines(map_of(each), inner, style)


def lines_with_keys(table: dict[str, Entry], start: str, style: Style) -> Iterator[str]:
    for name, entry in table.items():
        key = start + toml_key(name, style)
        if isinstance(entry.value, Dotted):
            yield from lines_with_keys(entry.value, key + ".", style)
        elif not is_section(entry):
            yield from (f"# {note}" for note in entry.before)
            after = f" # {entry.after}" if entry.after else ""
            yield f"{key} = {in_brackets(entry.value, style, ON_TOML_LINE)}{after}"


# --- YAML ---


# What is put after some of the texts
MORE_LINES = ["", "", "", "\n", "\n\n  deeper\n  \nlast", "\n\n"]


def in_yaml(document: dict[str, Entry], seed: int) -> dict[str, Entry]:
    """The document with brackets around some maps and lists, texts of several lines, and nothing
    in the place of some empty texts and maps. It depends on the name alone, so all versions have
    the same."""

    def pick[T](name: str, forms: list[T]) -> T:
        return random.Random(f"{seed} {name}").choice(forms)

    def shape(name: str, entry: Entry, in_block: bool) -> Entry:
        value = entry.value
        in_block = in_block and pick(name, [True, True, False])
        if value == {} and not name.endswith("[]") and pick(name, [True, False]):
            value = None
        elif isinstance(value, dict):
            entries = ((key, shape(key, each, in_block)) for key, each in value.items())
            value = Block(entries) if in_block else dict(entries)
        elif isinstance(value, list):
            items = (shape(name + "[]", each, in_block) for each in value)
            value = BlockList(items) if in_block else list(items)
        elif isinstance(value, str) and value.startswith("text"):
            value += pick(name, MORE_LINES)
        elif value == "" and pick(name, [True, False]):
            value = None
        after = "" if isinstance(value, str) and "\n" in value else entry.after
        return Entry(value, entry.before, after)

    return Block((name, shape(name, entry, True)) for name, entry in document.items())


def yaml_style(author: random.Random, has_comments: bool) -> Style:
    step = author.choice(["  ", "    "])
    return Style(
        step=step,
        has_short_lists=author.random() < 0.5,
        has_last_comma=author.random() < 0.5,
        is_ascii=author.random() < 0.2,
        has_single_quotes=author.random() < 0.5,
        line_end="\r\n" if author.random() < 0.1 else "\n",
        list_step=author.choice(["", step]),
        dash=author.choice(["- ", "- ", "-   "]),
        has_gaps=author.random() < 0.3,
        has_marker=author.random() < 0.2,
        has_long_texts=author.random() < 0.5,
        has_quotes=author.random() < 0.3,
    )


# What programs can take for something else than a text
YAML_WORDS = {"null", "true", "false", "yes", "no", "on", "off", "y", "n"}


def yaml_scalar(value: Scalar, style: Style) -> str:
    if not isinstance(value, str):
        return quoted(value, style)
    is_simple = re.fullmatch(r"[a-z]([\w /.-]*\w)?", value, re.ASCII) and value not in YAML_WORDS
    if is_simple and not style.has_quotes:
        return value
    if style.has_single_quotes and value.isprintable():
        return "'" + value.replace("'", "''") + "'"
    return quoted(value, style)


IN_YAML = Notation("#", lambda name, style: yaml_scalar(name, style) + ": ", yaml_scalar)


def to_yaml(document: dict[str, Entry], style: Style) -> str:
    parts = ["\n".join(yaml_lines(Block([each]), "", style)) for each in document.items()]
    text = ("\n\n" if style.has_gaps else "\n").join(parts) or "{}"
    return ("---\n" if style.has_marker else "") + text + "\n"


def yaml_lines(value: Block | BlockList, indent: str, style: Style) -> Iterator[str]:
    if isinstance(value, Block):
        entries = [(yaml_scalar(name, style) + ":", entry) for name, entry in value.items()]
    else:
        entries = [("-", entry) for entry in value]
    for start, entry in entries:
        yield from (f"{indent}# {note}" for note in entry.before)
        inner, after = entry.value, f" # {entry.after}" if entry.after else ""
        if not isinstance(inner, Block | BlockList) or not inner:
            text = yaml_value(inner, indent, style)
            # In the lines of a text it would be a part of it
            head, *rest = text.split("\n") if text.startswith(" |") else [text]
            yield indent + "\n".join([start + head + after, *rest])
        elif start == "-":
            # Its first line is that of the dash
            first, *rest = yaml_lines(inner, indent + " " * len(style.dash), style)
            yield from [indent + style.dash + first.lstrip(), *rest]
        else:
            yield indent + start + after
            step = style.list_step if isinstance(inner, BlockList) else style.step
            yield from yaml_lines(inner, indent + step, style)


def yaml_value(value: Value, indent: str, style: Style) -> str:
    """What comes after a colon or a dash"""
    if value is None and style.has_long_texts:
        return ""
    inner = "\n" + indent + style.step
    if style.has_long_texts and isinstance(value, str) and re.match(r"\w", value):
        if re.fullmatch(r"text \d+", value):
            return " " + yaml_scalar(value, style).replace(" ", inner)
        if "\n" in value and not value.endswith("\n\n"):
            lines = value.removesuffix("\n").split("\n")
            head = " |" if value.endswith("\n") else " |-"
            return head + "".join(inner + line if line else "\n" for line in lines)
    return " " + in_brackets(value, style, IN_YAML, indent)


class OnceLoader(yaml.SafeLoader):
    """A key that is there twice is an error."""


def read_map(loader: yaml.SafeLoader, node: yaml.MappingNode) -> dict[str, Plain]:
    pairs = ((loader.construct_object(each, deep=True) for each in pair) for pair in node.value)
    return no_twice([(name, value) for name, value in pairs])


OnceLoader.add_constructor("tag:yaml.org,2002:map", read_map)


def from_yaml(text: str) -> Plain:
    return yaml.load(text, OnceLoader)


# --- all of them ---


@dataclass
class Format:
    name: str
    style: Callable[[random.Random, bool], Style]
    write: Callable[[dict[str, Entry], Style], str]
    read: Callable[[str], Plain]
    can_have_comments: bool = True
    # Gives a document what only this format has
    shape: Callable[[dict[str, Entry], int], dict[str, Entry]] = lambda document, _: document


FORMATS = {
    each.name: each
    for each in (
        Format("json", json_style, to_json, from_json, shape=with_null),
        Format("toml", toml_style, to_toml, tomllib.loads, shape=in_toml),
        Format("yaml", yaml_style, to_yaml, from_yaml, shape=in_yaml),
    )
}
