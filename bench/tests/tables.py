"""Random tables, work of two sides on them, and what a merge by rows and columns has to make of
it (D13).

Each row and each column has a number that the program never sees. So the model knows which ones
are the same."""

import csv
import io
import itertools
import random
from collections.abc import Iterable
from dataclasses import dataclass


@dataclass
class Table:
    # In the order of the file. The keys are the numbers of the columns and rows.
    names: dict[int, str]
    # A row that one side added has nothing in a column that the other side added
    rows: dict[int, dict[int, str | None]]
    # The column that tells the rows apart
    key: int | None
    has_header: bool = True


# --- random tables ---

ODD_CELLS = ["", " ", "a, b", 'say "hi"', "two\nlines", "x;y", "|", " 1", "é", "0", "0"]


class Author:
    """Makes up tables and changes them"""

    def __init__(self, seed: int) -> None:
        self.random = random.Random(seed)
        self.made = itertools.count(2)

    def table(self) -> Table:
        kind = self.random.choice(["id", "id", "first", "first", "no header", "no key"])
        # Without a key, only the cells tell the rows apart
        count = self.random.randrange(5, 8) if kind == "no key" else self.random.randrange(2, 7)
        names = {number: f"c{number}" for number in itertools.islice(self.made, count)}
        key = next(iter(names)) if kind != "no key" else None
        if kind == "id":
            key = self.random.choice(list(names))
            names[key] = self.random.choice(["id", "ID", "Key", "name", " uuid"])
        table = Table(names, {}, key, kind != "no header")
        for _ in range(self.random.randrange(12)):
            self.add_row(table)
        return table

    def cell(self, table: Table) -> str:
        roll = self.random.random()
        if table.key is not None and roll < 0.25:
            return self.random.choice(ODD_CELLS)
        return str(next(self.made)) if roll < 0.7 else f"text {next(self.made)}"

    def add_row(self, table: Table) -> None:
        row: dict[int, str | None] = {number: self.cell(table) for number in table.names}
        first = table.key if table.key is not None else next(iter(table.names))
        # No two keys that differ only in their digits, which would look like a new number
        letters = str(next(self.made)).translate(str.maketrans("0123456789", "abcdefghij"))
        row[first] = f"r-{letters}" if table.key else self.random.choice("xy")
        put(table.rows, next(self.made), row, self.random.randrange(len(table.rows) + 1))

    def change(self, table: Table) -> None:
        """Do one thing to a table."""
        roll = self.random.random()
        first = table.key if table.key is not None else next(iter(table.names))
        others = [number for number in table.names if number != first]
        if not table.rows or roll < 0.2:
            self.add_row(table)
        elif roll < 0.3:
            del table.rows[self.random.choice(list(table.rows))]
        elif roll < 0.35:
            row = self.random.choice(list(table.rows))
            put(table.rows, row, table.rows.pop(row), self.random.randrange(len(table.rows) + 1))
        elif roll < 0.8 or not table.has_header:
            row = self.random.choice(list(table.rows.values()))
            row[self.random.choice(others)] = self.cell(table)
        elif roll < 0.86:
            number = next(self.made)
            put(table.names, number, f"c{number}", self.random.randrange(len(table.names) + 1))
            for row in table.rows.values():
                row[number] = self.cell(table)
        elif roll < 0.92 and len(others) > (1 if table.key is not None else 3):
            number = self.random.choice(others)
            for cells in (table.names, *table.rows.values()):
                del cells[number]
        elif roll < 0.96:
            table.names[self.random.choice(others)] = f"c{next(self.made)}"
        else:
            number = self.random.choice(list(table.names))
            place = self.random.randrange(len(table.names))
            put(table.names, number, table.names.pop(number), place)


def put[T](all: dict[int, T], number: int, value: T, place: int) -> None:
    """Put an entry at a place of a map."""
    rest = list(all.items())
    all.clear()
    all.update([*rest[:place], (number, value), *rest[place:]])


# --- the merge ---


class Model:
    """Merges three versions of a table. Where both sides changed the same, the own version
    stays."""

    def __init__(self, base: Table, own: Table, their: Table) -> None:
        self.base, self.own, self.their = base, own, their
        self.has_clashes = False
        names = self.merge_names()
        rows = {number: row for number, row in self.merge_rows(names)}
        self.result = Table(names, rows, base.key, base.has_header)
        for versions in (
            (base.names, own.names, their.names),
            (base.rows, own.rows, their.rows),
        ):
            is_own_new, is_their_new = new_orders(*versions)
            orders = [
                [n for n in side if n in versions[1] and n in versions[2]] for side in versions[1:]
            ]
            self.has_clashes |= is_own_new == is_their_new and orders[0] != orders[1]

    def pick[T: str | None](self, base: str | None, own: T, their: T) -> T:
        if own in (base, their):
            return their
        self.has_clashes |= their != base
        return own

    def merge_names(self) -> dict[int, str]:
        names = {}
        for number in self.base.names | self.own.names | self.their.names:
            old, own, their = (
                version.names.get(number) for version in (self.base, self.own, self.their)
            )
            if own is not None and their is not None:
                names[number] = self.pick(old, own, their)
            elif old is None:
                names[number] = own or their or ""
            elif own is not None or their is not None:
                # Somebody deleted it
                side = self.own if own is not None else self.their
                if self.has_changes(side, number):
                    self.has_clashes = True
                    names |= {number: own} if own is not None else {}
        return names

    def has_changes(self, side: Table, number: int) -> bool:
        """Whether a side has other cells in a column, or new ones."""
        return side.names[number] != self.base.names[number] or any(
            row[number] != self.base.rows.get(n, {}).get(number, "") for n, row in side.rows.items()
        )

    def merge_rows(self, names: dict[int, str]) -> Iterable[tuple[int, dict[int, str | None]]]:
        for number in self.base.rows | self.own.rows | self.their.rows:
            old, own, their = (
                version.rows.get(number) for version in (self.base, self.own, self.their)
            )
            side = own or their
            if side is None:
                continue
            if old and (own is None or their is None):
                if all(side[n] == cell for n, cell in old.items() if n in side):
                    continue
                self.has_clashes = True
                if own is None:
                    continue
            old, own, their = old or {}, own or {}, their or {}
            yield (
                number,
                {
                    n: self.pick(old.get(n), own[n], their[n])
                    if n in own and n in their
                    else own.get(n, their.get(n))
                    for n in names
                },
            )


def readings(base: Table, own: Table, their: Table) -> Iterable[tuple[Table, Table]]:
    """The two sides as the program can see them. A column with another name can also be a new one
    in the place of the old one."""
    for changes in itertools.product(ways(base, own, their), ways(base, their)):
        sides = [
            Table(
                {new.get(n, n): name for n, name in side.names.items()},
                {
                    number: {new.get(n, n): cell for n, cell in row.items()}
                    for number, row in side.rows.items()
                },
                side.key,
                side.has_header,
            )
            for side, new in zip((own, their), new_numbers(own, their, *changes), strict=True)
        ]
        yield sides[0], sides[1]


def new_numbers(own: Table, their: Table, *changes: Iterable[int]) -> list[dict[int, int]]:
    """Other numbers for the columns that are new. Two with the same name are the same one."""
    mine, other = ({n: -n for n in new} for new in changes)
    for n in mine.keys() & other.keys():
        if own.names[n] != their.names[n]:
            other[n] = -1000 - n
    return [mine, other]


def ways(base: Table, side: Table, other: Table | None = None) -> list[tuple[int, ...]]:
    """Columns that can be new, in all combinations. None of them is new in the first one."""
    if base.has_header:
        both = [n for n in base.rows if n in side.rows]
        cells = {
            n: ([base.rows[row][n] for row in both], [side.rows[row][n] for row in both])
            for n, name in side.names.items()
            if name != base.names.get(n, name)
        }
        unclear = [n for n, (old, new) in cells.items() if old != new or len(set(old)) < 2]
        if other is not None:
            # Both sides added it, and one of them gave it another name
            names = {n: name for n, name in other.names.items() if n not in base.names}
            unclear += [n for n, name in names.items() if side.names.get(n, name) != name]
    else:
        # A cell of the first row looks like a name
        old, new = (next(iter(table.rows.values()), {}) for table in (base, side))
        unclear = [n for n in side.names if old.get(n) != new.get(n)]
    return [
        some for count in range(len(unclear) + 1) for some in itertools.combinations(unclear, count)
    ]


def has_cells(rows: Iterable[Iterable[str]], base: Table, own: Table, their: Table) -> bool:
    """Whether no change got lost, whichever rows are the same. No two rows have the same cell.
    Cells of a new column go with their row, which the other side can have deleted."""
    old, mine, other = (
        cells_of(
            [cell for n, cell in row.items() if n in base.names] for row in version.rows.values()
        )
        for version in (base, own, their)
    )
    made = cells_of(rows)
    both = cells_of(row.values() for side in (own, their) for row in side.rows.values())
    names = cells_of([own.names.values(), their.names.values()])
    return (old & mine & other) | (mine - old) | (other - old) <= made <= both | names


def cells_of(rows: Iterable[Iterable[str | None]]) -> set[str | None]:
    return {cell for row in rows for cell in row} - {"", None}


def new_orders[T](base: dict[int, T], own: dict[int, T], their: dict[int, T]) -> list[bool]:
    """Whether each side changed the order of what all three versions have."""
    old = [n for n in base if n in own and n in their]
    return [[n for n in side if n in old] != old for side in (own, their)]


def has_order[T](
    made: list[int], base: dict[int, T], own: dict[int, T], their: dict[int, T]
) -> bool:
    """The order is that of the view, or that of the other side when only this one changed it."""
    known = made
    if new_orders(base, own, own) + new_orders(base, their, their) != [False] * 4:
        # A new row has no sure place next to one that moved
        known = [n for n in made if n in base and n in own and n in their]
    is_own_new, is_their_new = new_orders(base, own, their)
    sides = [their] if is_their_new and not is_own_new else [own] if is_own_new else [own, their]
    return all([n for n in known if n in side] == [n for n in side if n in known] for side in sides)


# --- how files look ---


@dataclass
class Look:
    delimiter: str = ","
    # Which cells have quotes that do not need any
    quotes: str = "none"
    line_end: str = "\n"
    has_last_line_end: bool = True
    has_mark: bool = False

    def write(self, table: Table) -> str:
        end = self.line_end if self.has_last_line_end else ""
        return ("\ufeff" if self.has_mark else "") + self.line_end.join(self.lines(table)) + end

    def lines(self, table: Table) -> list[str]:
        rows = [table.names] if table.has_header else []
        cells = ([row[number] for number in table.names] for row in [*rows, *table.rows.values()])
        return [self.delimiter.join(map(self.quote, row)) or '""' for row in cells]

    def quote(self, cell: str | None) -> str:
        if cell is None:
            return ""
        needs_quotes = any(letter in cell for letter in (self.delimiter, '"', "\n"))
        if needs_quotes or self.quotes == "all" or (self.quotes == "texts" and "e" in cell):
            return '"' + cell.replace('"', '""') + '"'
        return cell

    def read(self, text: str) -> list[list[str]]:
        file = io.StringIO(text.removeprefix("\ufeff"), newline="")
        return list(csv.reader(file, delimiter=self.delimiter, strict=True))


def look(author: random.Random, delimiter: str) -> Look:
    return Look(
        delimiter,
        author.choice(["none", "none", "texts", "all"]),
        author.choice(["\n", "\n", "\r\n"]),
        author.random() < 0.8,
        author.random() < 0.1,
    )
