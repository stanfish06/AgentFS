"""Fixtures: a small workspace on the btrfs volume and the candidates that keep it."""

import os
import shutil
from collections.abc import Iterator
from pathlib import Path

import pytest

from agentfs_bench import driver
from agentfs_bench.candidates import CANDIDATES, Candidate

BUILD_DIRS = ("node_modules", "target")


@pytest.fixture
def volume() -> Iterator[Path]:
    root = Path(os.environ["AGENTFS_VOLUME"]) / f"checks-{os.getpid()}"
    root.mkdir()
    yield root
    shutil.rmtree(root)


@pytest.fixture
def source(volume: Path) -> Iterator[Path]:
    path = volume / "source"
    driver.create(path)
    files = {
        "lockfile": "version 1",
        "src/main.txt": "main\n" * 50,
        "src/lib/util.txt": "util\n" * 50,
        "data/table.csv": "id,value\n" + "".join(f"{i},{i * i}\n" for i in range(2000)),
        "data/old/report.txt": "report",
        "node_modules/pkg/index.js": "version 1",
        "target/debug/app": "built from version 1",
    }
    for name, text in files.items():
        (path / name).parent.mkdir(parents=True, exist_ok=True)
        (path / name).write_text(text)
    yield path
    driver.delete(path)


@pytest.fixture(params=[name for name in CANDIDATES if name != "plain-copy"])
def candidate(request: pytest.FixtureRequest, volume: Path, source: Path) -> Iterator[Candidate]:
    made = CANDIDATES[request.param](volume, BUILD_DIRS)
    made.load(source)
    yield made
    made.close()
