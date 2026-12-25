"""The measurements. Each takes a loaded candidate and yields named numbers."""

import json
import os
import statistics
import subprocess
import time
from collections.abc import Callable, Iterator
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from multiprocessing import get_context
from pathlib import Path

from agentfs_bench import driver
from agentfs_bench.candidates import Candidate, Checkpoint, PlainCopy
from agentfs_bench.config import Config
from agentfs_bench.sources import Project, Workspace, data_step

# metric name, value, unit
Number = tuple[str, float, str]
MB = 1_000_000


def timed(action: Callable[[], object]) -> float:
    start = time.perf_counter()
    action()
    return time.perf_counter() - start


def high(values: list[float]) -> float:
    """95th percentile, or the maximum of a short list."""
    return statistics.quantiles(values, n=20)[-1] if len(values) >= 20 else max(values)


def used_bytes(volume: Path) -> int:
    subprocess.run(["btrfs", "filesystem", "sync", volume], check=True, capture_output=True)
    info = os.statvfs(volume)
    return (info.f_blocks - info.f_bfree) * info.f_frsize


def wait_for_cleanup(volume: Path) -> None:
    """Wait until btrfs has freed deleted subvolumes, which it does in the background."""
    readings = [used_bytes(volume)]
    while len(readings) < 5 or len(set(readings[-5:])) > 1:
        time.sleep(0.3)
        readings.append(used_bytes(volume))
        if len(readings) > 400:
            raise RuntimeError("the volume does not come to rest, is something else using it?")


def checkpoint_numbers(taken: list[Checkpoint]) -> Iterator[Number]:
    waits = [c.seconds * 1000 for c in taken]
    yield "checkpoint, median", statistics.median(waits), "ms"
    yield "checkpoint, p95", high(waits), "ms"
    background = [c.background_seconds * 1000 for c in taken]
    yield "checkpoint, background work", statistics.median(background), "ms"


def build(
    candidate: Candidate, project: Project, workspace: Workspace, config: Config, volume: Path
) -> Iterator[Number]:
    """Agents branch from a warm workspace, change one file each and build at once."""
    agents = range(config.agents)
    before = used_bytes(volume)
    views: list[Path] = []
    yield (
        "open one view",
        timed(lambda: views.extend(candidate.open(f"a{n}") for n in agents))
        / (config.agents)
        * 1000,
        "ms",
    )

    def change(agent: int, step: int) -> None:
        with (views[agent] / project.edit).open("a") as handle:
            handle.write(project.line.format(agent=agent, step=step))

    jobs = max(1, (os.cpu_count() or 1) // config.agents)
    change(0, 0)
    yield "build, one agent", timed(lambda: workspace.run(views[0], project.command, jobs)), "s"
    for agent in agents:
        change(agent, 1)
    with ThreadPoolExecutor(config.agents) as pool:
        work = [(view, project.command, jobs) for view in views]
        yield (
            "build, all agents",
            timed(lambda: list(pool.map(lambda a: workspace.run(*a), work))),
            "s",
        )
    yield "disk used by the builds", (used_bytes(volume) - before) / MB, "MB"

    taken = []
    for step in range(config.build.checkpoints):
        for agent in agents:
            change(agent, step + 2)
            taken.append(candidate.checkpoint(f"a{agent}"))
    yield from checkpoint_numbers(taken)
    yield "branch from a live view", timed(lambda: candidate.branch("a0", "child")) * 1000, "ms"
    yield "restore", timed(lambda: candidate.restore(taken[0], "old")) * 1000, "ms"


def data(candidate: Candidate, config: Config, volume: Path) -> Iterator[Number]:
    """Analysis agents work on tables and office files, with a checkpoint per step."""
    views = [candidate.open(f"a{n}") for n in range(config.agents)]
    before = used_bytes(volume)
    steps: list[float] = []
    taken: list[Checkpoint] = []
    # Fresh processes: forking one that has pyarrow threads can deadlock
    with (
        ProcessPoolExecutor(config.agents, mp_context=get_context("spawn")) as processes,
        ThreadPoolExecutor(config.agents) as pool,
    ):

        def agent_run(agent: int) -> None:
            for step in range(config.data.steps):
                work = processes.submit(data_step, views[agent], config.data, agent, step)
                steps.append(timed(work.result))
                taken.append(candidate.checkpoint(f"a{agent}"))

        list(processes.map(abs, range(config.agents)))  # start every process first
        yield (
            "all steps, all agents",
            timed(lambda: list(pool.map(agent_run, range(config.agents)))),
            "s",
        )
    yield "one step, median", statistics.median(steps) * 1000, "ms"
    yield from checkpoint_numbers(taken)
    yield "disk per checkpoint", (used_bytes(volume) - before) / MB / len(taken), "MB"


def _fio(folders: list[Path], config: Config) -> Iterator[Number]:
    options = config.io
    command = ["fio", "--output-format=json", "--ioengine=psync", "--rw=randrw", "--time_based"]
    command += [f"--rwmixread={options.read_percent}", f"--bs={options.block_kb}k"]
    command += [f"--size={options.file_mb}m", f"--runtime={options.seconds}"]
    command += [f"--fsync={options.fsync_every}", "--group_reporting", "--thread"]
    for number, folder in enumerate(folders):
        command += [f"--name=agent{number}", f"--directory={folder}"]
    done = subprocess.run(command, check=True, capture_output=True, text=True)
    job = json.loads(done.stdout)["jobs"][0]
    yield "read", job["read"]["bw_bytes"] / MB, "MB/s"
    yield "write", job["write"]["bw_bytes"] / MB, "MB/s"
    yield "write, p99", job["write"]["clat_ns"]["percentile"]["99.000000"] / 1e6, "ms"
    yield "fsync, p99", job["sync"]["lat_ns"]["percentile"]["99.000000"] / 1e6, "ms"


def _places(candidate: Candidate, agents: int) -> Iterator[tuple[str, list[Path]]]:
    """Each agent in a view of its own, then all of them in one shared view."""
    yield "own views", [candidate.open(f"a{n}") for n in range(agents)]
    yield "one shared view", [candidate.open("shared")] * agents


def io(candidate: Candidate, config: Config) -> Iterator[Number]:
    """Agents read and write one large file each at the same time."""
    for place, folders in _places(candidate, config.agents):
        for name, value, unit in _fio(folders, config):
            yield f"{place}: {name}", value, unit


def small_files(candidate: Candidate, config: Config) -> Iterator[Number]:
    """Agents create, stat, read and delete many small files at the same time."""
    options = config.small_files
    for place, folders in _places(candidate, config.agents):
        for phase, seconds in driver.small_files(options.files, options.bytes, folders).items():
            yield f"{place}: {phase}", options.files * config.agents / seconds / 1000, "k files/s"


def _cached_bytes() -> int:
    group = Path("/proc/self/cgroup").read_text().strip().split("::")[1]
    stats = Path(f"/sys/fs/cgroup{group}/memory.stat").read_text().split()
    return int(stats[stats.index("file") + 1])


def _read_all(folder: Path) -> int:
    total = 0
    for here, _, files in os.walk(folder):
        for name in files:
            path = Path(here) / name
            if not path.is_symlink():
                total += len(path.read_bytes())
    return total


def _forget(folder: Path) -> None:
    """Drop the cached pages of every file below a folder."""
    for here, _, files in os.walk(folder):
        for name in files:
            path = Path(here) / name
            if not path.is_symlink():
                handle = os.open(path, os.O_RDONLY)
                os.posix_fadvise(handle, 0, 0, os.POSIX_FADV_DONTNEED)
                os.close(handle)


def memory(
    candidate: Candidate, source: Path, project: Project, config: Config, volume: Path
) -> Iterator[Number]:
    """Every agent reads the same dependencies. Counts the page cache this fills."""
    views = [candidate.open(f"a{n}") for n in range(config.agents)]
    used_bytes(volume)  # written pages cannot be dropped before they are on disk
    for folder in (source, candidate.root / "layers", *views):
        _forget(folder)
    before = _cached_bytes()
    content = _read_all(views[0] / project.build_dirs[0])
    first = _cached_bytes() - before
    for view in views[1:]:
        _read_all(view / project.build_dirs[0])
    yield "content read by one agent", content / MB, "MB"
    yield "page cache, one agent", first / MB, "MB"
    yield "page cache, all agents", (_cached_bytes() - before) / MB, "MB"


def history(candidate: Candidate, config: Config) -> Iterator[Number]:
    """One view collects many checkpoints. Shows what slows down as they pile up."""
    count = config.history.checkpoints
    window = max(1, count // 10)
    view = candidate.open("a")
    files = config.small_files

    def load(when: str) -> Iterator[Number]:
        phases = driver.small_files(files.files, files.bytes, [view])
        for phase in ("create", "stat"):
            yield f"{phase} {when}", files.files / phases[phase] / 1000, "k files/s"

    yield from load("before")
    taken = []
    for step in range(count):
        (view / f"note-{step % 50}.txt").write_text(f"{step}\n" * 1000)
        taken.append(candidate.checkpoint("a").seconds * 1000)
    yield f"checkpoint, first {window}", statistics.median(taken[:window]), "ms"
    yield f"checkpoint, last {window}", statistics.median(taken[-window:]), "ms"
    yield from load("after")


def too_slow(candidate: Candidate, workload: str) -> bool:
    """Copying a tree of gigabytes a thousand times says nothing new."""
    return isinstance(candidate, PlainCopy) and workload == "history"
