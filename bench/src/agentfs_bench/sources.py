"""Builds the workspaces every candidate starts from."""

import os
import random
import shutil
import sqlite3
import subprocess
from collections.abc import Sequence
from pathlib import Path

import openpyxl
import pyarrow as pa
from pyarrow import compute, csv, parquet
from pydantic import BaseModel

from agentfs_bench import driver
from agentfs_bench.config import Data

BENCH = Path(__file__).parents[2]
CACHE = BENCH / ".cache"

# Shows a folder at the path the builds expect, in a mount namespace of the command
AT_WORK = '"$0" bind "$1" "$2" >/dev/null && cd "$2" && shift 2 && exec "$@"'


class Project(BaseModel):
    name: str
    build_dirs: tuple[str, ...]
    # File an agent edits before it builds, and the line it adds
    edit: str
    line: str
    command: tuple[str, ...]


PROJECTS = {
    "rust": Project(
        name="rust",
        build_dirs=("target",),
        edit="crates/core/main.rs",
        line="#[allow(dead_code)] const AGENT_{agent}_{step}: u32 = {step};\n",
        command=("cargo", "build", "--quiet", "--offline", "--locked"),
    ),
    "web": Project(
        name="web",
        build_dirs=("node_modules", "dist"),
        edit="src/main.tsx",
        line="export const agent{agent}step{step} = {step};\n",
        command=("sh", "-c", "node_modules/.bin/tsc --noEmit && node_modules/.bin/vite build"),
    ),
}


class Workspace:
    """Runs commands with a view at one fixed path, as each sandbox would see it.

    Build tools store absolute paths, so a build folder is only reusable there.
    """

    def __init__(self, volume: Path) -> None:
        self.work = volume / "work"
        self.work.mkdir()

    def run(self, view: Path, command: Sequence[str | Path], jobs: int) -> None:
        env = os.environ | {
            "CARGO_HOME": str(CACHE / "cargo"),
            "CARGO_BUILD_JOBS": str(jobs),
            "CI": "true",
        }
        full = ["unshare", "--mount", "sh", "-c", AT_WORK, driver.DRIVER, view, self.work, *command]
        done = subprocess.run(full, env=env, capture_output=True, text=True, check=False)
        if done.returncode != 0:
            raise RuntimeError(f"{command} failed in {view}:\n{done.stdout}{done.stderr}")


def build_project(project: Project, path: Path, workspace: Workspace) -> None:
    """Create a subvolume with the project and its finished build."""
    origin = CACHE / project.name
    if not origin.exists():
        raise SystemExit("downloads are missing, run 'make fetch'")
    driver.create(path)
    shutil.copytree(origin, path, symlinks=True, dirs_exist_ok=True)
    workspace.run(path, project.command, os.cpu_count() or 1)


# --- workspace of an analysis agent: tables, sheets, a database and images ---


def _table(rng: random.Random, rows: int) -> pa.Table:
    value = 100.0
    values = []
    for _ in range(rows):
        value += rng.gauss(0, 0.5)
        values.append(round(value, 3))
    return pa.table(
        {
            "id": range(rows),
            "sensor": [f"sensor-{rng.randrange(40)}" for _ in range(rows)],
            "value": values,
        }
    )


def build_data(options: Data, path: Path) -> None:
    rng = random.Random(1)
    driver.create(path)
    for folder in ("tables", "sheets", "images", "drafts"):
        (path / folder).mkdir()
    for number in range(options.tables):
        table = _table(rng, options.table_rows)
        csv.write_csv(table, path / f"tables/readings-{number}.csv")
        if number % 4 == 0:
            parquet.write_table(table, path / f"tables/readings-{number}.parquet")
    for number in range(options.sheets):
        book = openpyxl.Workbook(write_only=True)
        sheet = book.create_sheet("readings")
        for row in range(options.sheet_rows):
            sheet.append([row, f"sensor-{row % 40}", rng.random(), rng.random()])
        book.save(path / f"sheets/report-{number}.xlsx")
    with sqlite3.connect(path / "readings.db") as database:
        database.execute("create table readings (id integer primary key, sensor text, value real)")
        rows = ((n, f"sensor-{n % 40}", rng.random()) for n in range(options.database_rows))
        database.executemany("insert into readings values (?, ?, ?)", rows)
    database.close()
    for number in range(options.images):
        (path / f"images/chart-{number}.png").write_bytes(rng.randbytes(1_000_000))


def data_step(view: Path, options: Data, agent: int, step: int) -> None:
    """What one tool call of an analysis agent does to its files."""
    rng = random.Random(agent * 10_000 + step)
    number = rng.randrange(options.tables)
    source = path = view / f"tables/readings-{number}.csv"
    table = csv.read_csv(source)
    match step % 5:
        case 0:  # clean a table and write it back whole
            kept = table.filter(compute.field("value") > 90 + rng.random())
            csv.write_csv(kept, path)
        case 1:  # append new readings
            with path.open("a") as handle:
                handle.writelines(f"{n},sensor-1,{rng.random()}\n" for n in range(500))
        case 2:  # change cells of a sheet, which rewrites the file
            path = view / f"sheets/report-{rng.randrange(options.sheets)}.xlsx"
            book = openpyxl.load_workbook(path)
            for row in range(2, 12):
                book["readings"].cell(row=row, column=3, value=rng.random())
            book.save(path)
        case 3:  # update rows of the database in place
            with sqlite3.connect(view / "readings.db") as database:
                ids = [(rng.random(), rng.randrange(options.database_rows)) for _ in range(200)]
                database.executemany("update readings set value = ? where id = ?", ids)
            database.close()
        case _:  # leave an intermediate result and a chart
            grouped = table.group_by("sensor").aggregate([("value", "mean")])
            parquet.write_table(grouped, view / f"drafts/means-{agent}-{step}.parquet")
            (view / f"images/new-{agent}-{step}.png").write_bytes(rng.randbytes(300_000))
