"""Fixtures for each test's workspace, storage candidates and daemon."""

import os
import secrets
import subprocess
from collections.abc import Callable, Iterator
from pathlib import Path

import pytest

from agentfs_bench import driver
from agentfs_bench.candidates import CANDIDATES, Candidate

from .daemon import Daemon, Disk, Sandbox, delete_subvolumes

# Show the values when a check in one of these fails
pytest.register_assert_rewrite("tests.lists", "tests.model")

BUILD_DIRS = ("node_modules", "target")


@pytest.fixture
def volume() -> Iterator[Path]:
    # If cleanup fails, report that failure without blocking every later test.
    root = Path(os.environ["AGENTFS_VOLUME"]) / f"checks-{secrets.token_hex(6)}"
    root.mkdir()
    yield root
    # The Git depth case exceeds the process's open-file limit if cleanup
    # holds a descriptor at every level. GNU rm walks with bounded handles.
    subprocess.run(["rm", "-r", "--one-file-system", "--", root], check=True)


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


@pytest.fixture
def daemon(volume: Path) -> Iterator[Daemon]:
    made = Daemon(volume)
    made.start()
    yield made
    assert made.stop() == 0
    log = made.log.read_text()
    assert "panic" not in log and "cannot" not in log, log
    delete_subvolumes(made.store)


@pytest.fixture
def sandbox() -> Iterator[Callable[[str], Sandbox]]:
    made: list[Sandbox] = []

    def create(name: str) -> Sandbox:
        made.append(Sandbox(name))
        return made[-1]

    yield create
    for each in made:
        each.close()


@pytest.fixture
def disk(volume: Path) -> Iterator[Disk]:
    made = Disk(volume)
    yield made
    made.daemon.stop()
    if made.mounted.is_mount():
        made.unmount()
