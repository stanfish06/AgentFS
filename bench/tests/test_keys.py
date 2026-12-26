"""Merges of data files by their keys, by the program alone (D13)."""

import copy
import json
import random
import re
import subprocess
from collections import Counter
from pathlib import Path

import pytest

from . import tables
from .daemon import AGENTFS
from .documents import (
    FORMATS,
    Author,
    Entry,
    Format,
    Model,
    Plain,
    Space,
    Style,
    Unsure,
    agrees,
    arrange,
    walk,
)


class Files:
    """Three versions of a file in a folder"""

    def __init__(self, folder: Path, format: str) -> None:
        self.folder, self.format = folder, format

    def merge(self, base: str, own: str, their: str) -> tuple[bool, str, str]:
        """Whether it worked, the file and what the program said."""
        for name, text in {"base": base, "own": own, "their": their}.items():
            (self.folder / name).write_text(text, newline="")
        done = subprocess.run(
            [AGENTFS, "merge-keys", self.format, *["base", "own", "their"] * 2],
            cwd=self.folder,
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert done.returncode in (0, 1), done.stdout + done.stderr
        assert not done.stderr
        with (self.folder / "own").open(newline="") as file:
            return done.returncode == 0, file.read(), done.stdout


def names_of(path: list[str]) -> str:
    """How the program names a place in a file, up to the first list."""
    names = path[: next((n for n, name in enumerate(path) if name in ("[]", "[id]")), len(path))]
    is_simple = re.compile(r'[^\x00-\x20."\x7f]+').fullmatch
    return ".".join(
        name if is_simple(name) else json.dumps(name, ensure_ascii=False) for name in names
    )


def check(files: Files, format: Format, seed: int) -> str:
    """Merge the work of two sides on a random document. Returns how it went."""
    rng = random.Random(seed)
    has_comments = format.can_have_comments and rng.random() < 0.5
    author = Author(seed, has_comments)
    base = author.document()
    start = copy.deepcopy(base)
    if rng.random() < 0.3:
        # Both do the same
        author.change(start)
    own, their = copy.deepcopy(start), copy.deepcopy(start)
    for side in (own, their):
        for _ in range(rng.randrange(1, 6)):
            author.change(side)
    base, own, their = (format.shape(version, seed) for version in (base, own, their))
    style = format.style(rng, has_comments)
    styles = [style] + [
        format.style(rng, has_comments) if rng.random() < 0.15 else style for _ in range(2)
    ]
    texts = [write(format, *each) for each in zip((base, own, their), styles, strict=True)]
    model = Model()
    expected = model.merge(base, own, their, [])
    assert isinstance(expected, dict)

    is_merged, text, said = files.merge(*texts)
    try:
        judge(format, model, expected, is_merged, text, said)
        # A comment decides whether a short list has one line, and each side can have another one
        has_one_look = styles == [style] * 3 and not (has_comments and style.has_short_lists)
        # Empty lines between the entries show only where there are two
        has_one_look &= not style.has_gaps or max(len(own), len(their)) > 1
        if has_one_look and (is_merged or not model.is_unsure) and is_exact(expected):
            arranged = arrange(expected, format.read(text))
            assert isinstance(arranged, dict)
            wanted = write(format, arranged, style)
            if any(isinstance(each.value, Space) for each in walk(expected)):
                # Each side can have put a name with the same start at another place
                assert sorted(text.splitlines()) == sorted(wanted.splitlines())
            else:
                assert text == wanted
    except AssertionError:
        for name, part in zip(("base", "own", "their", "made"), (*texts, text), strict=True):
            print(f"--- {name}\n{part}")
        print("--- said\n" + said)
        raise
    return "conflict" if model.clashes else "unsure" if model.is_unsure else "merged"


def write(format: Format, document: dict[str, Entry], style: Style) -> str:
    return format.write(document, style).replace("\n", style.line_end)


def is_exact(expected: dict[str, Entry]) -> bool:
    return not any(isinstance(each, Unsure) for each in walk(expected))


def judge(
    format: Format, model: Model, expected: dict[str, Entry], is_merged: bool, text: str, said: str
) -> None:
    assert "merged by lines" not in said and "would not have" not in said
    if model.clashes:
        assert not is_merged
        named = said.splitlines()
        for path in model.clashes[:20]:
            assert any(line.startswith(names_of(path)) for line in named), path
    elif not model.is_unsure:
        assert is_merged, said
    if model.is_unsure and not is_merged:
        return
    made: Plain = format.read(text)
    assert agrees(expected, made)
    assert text.count("\r\n") in (0, text.count("\n"))
    if is_exact(expected):
        notes = [note for each in walk(expected) for note in (*each.before, each.after) if note]
        assert sorted(re.findall(r"note \d+", text)) == sorted(notes)


def check_table(files: Files, seed: int) -> str:
    """Merge the work of two sides on a random table. Returns how it went."""
    author = tables.Author(seed)
    base = author.table()
    start = copy.deepcopy(base)
    if author.random.random() < 0.3:
        # Both do the same
        author.change(start)
    own, their = copy.deepcopy(start), copy.deepcopy(start)
    for side in (own, their):
        for _ in range(author.random.randrange(1, 6)):
            author.change(side)
    look = tables.look(author.random, author.random.choice(",,;\t|"))
    looks = [look] + [
        tables.look(author.random, look.delimiter) if author.random.random() < 0.15 else look
        for _ in range(2)
    ]
    texts = [each.write(table) for each, table in zip(looks, (base, own, their), strict=True)]
    # The first one is what the sides did
    readings = list(tables.readings(base, own, their))
    models = [tables.Model(base, *sides) for sides in readings]
    # Without a key, a changed row can be a new one
    rows = [list(table.rows.items()) for table in (base, own, their)]
    are_rows_clear = base.key is not None or rows[0] in rows[1:]

    is_merged, text, said = files.merge(*texts)
    if not all(look.lines(table) for table in (base, own, their)):
        assert "merged by lines" in said
        return "by lines"
    try:
        assert "merged by lines" not in said
        rows = looks[0].read(text)
        if is_merged:
            is_right = any(not each.has_clashes and fits(each, looks, text) for each in models)
            if not are_rows_clear:
                is_right |= tables.has_cells(rows, base, *readings[-1])
            assert is_right
        elif len(models) == 1 and are_rows_clear:
            assert models[0].has_clashes and "would not have" not in said
            assert fits(models[0], looks, text)
    except AssertionError:
        for name, part in zip(("base", "own", "their", "made"), (*texts, text), strict=True):
            print(f"--- {name}\n{part}")
        print("--- said\n" + said)
        raise
    if is_merged:
        return "missed" if models[0].has_clashes else "merged"
    return "conflict" if models[0].has_clashes else "needless"


def fits(model: tables.Model, looks: list[tables.Look], text: str) -> bool:
    """Whether a file is what the model has to get."""
    result = model.result
    rows = looks[0].read(text)
    # Without a header, no column has another place
    columns = sorted(result.names, key=lambda number: abs(number) % 1000)
    if result.has_header:
        numbers = {name: number for number, name in result.names.items()}
        if sorted(numbers) != sorted(rows[0]):
            return False
        columns = [numbers[name] for name in rows.pop(0)]
    # No two rows are the same
    numbers = {tuple(row[n] or "" for n in columns): number for number, row in result.rows.items()}
    if sorted(numbers) != sorted(map(tuple, rows)):
        return False
    made = [numbers[tuple(row)] for row in rows]
    if not model.has_clashes:
        base, own, their = model.base, model.own, model.their
        if not tables.has_order(columns, base.names, own.names, their.names):
            return False
        if not tables.has_order(made, base.rows, own.rows, their.rows):
            return False
    if looks != [looks[0]] * 3:
        return True
    names = {number: result.names[number] for number in columns}
    in_order = {number: result.rows[number] for number in made}
    return text == looks[0].write(tables.Table(names, in_order, None, result.has_header))


def test_long_line(tmp_path: Path) -> None:
    """A whole file can be one line. Going back to its start for each value takes minutes."""

    def text(first: dict[str, int], last: dict[str, int]) -> str:
        items = [{"id": n, "at": [n, n]} for n in range(40_000)]
        items[0] |= first
        items[-1] |= last
        return json.dumps(items)

    done = Files(tmp_path, "json").merge(text({}, {}), text({"a": 1}, {}), text({}, {"b": 2}))
    assert done == (True, text({"a": 1}, {"b": 2}), "")


@pytest.mark.parametrize("name", FORMATS)
def test_random_documents(tmp_path: Path, name: str) -> None:
    files = Files(tmp_path, name)
    seen = [check(files, FORMATS[name], seed) for seed in range(300)]
    assert {"merged", "conflict", "unsure"} == set(seen)


def test_random_tables(tmp_path: Path) -> None:
    files = Files(tmp_path, "csv")
    seen = Counter(check_table(files, seed) for seed in range(600))
    assert seen["merged"] > 200 and seen["conflict"] > 200
    # It can be careful without a need, but not often
    assert seen["needless"] * 20 < seen.total()
