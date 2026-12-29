"""The same edits, Git operations, builds and checkpoint bursts for every backend."""

import os
import random
import subprocess
import threading
import time
from collections.abc import Callable, Iterator
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from agentfs_bench.candidates import Candidate, Checkpoint, DaemonViews, PlainDirectory
from agentfs_bench.comparison import Comparison, Observation, Trial
from agentfs_bench.sources import Workspace
from agentfs_bench.workloads import timed

# The test fails if a build reads another agent's header or reuses an older result.
MAIN_C = """#include <stdlib.h>
int main(int argc, char **argv) {
    return argc != 3 || atoi(argv[1]) != AGENT_ID || atoi(argv[2]) != AGENT_VALUE;
}
"""


def space_check(volume: Path, config: Comparison) -> None:
    info = os.statvfs(volume)
    if info.f_bavail * info.f_frsize < config.reserve_mib << 20:
        raise RuntimeError(f"{volume} has less than {config.reserve_mib} MiB free")
    if info.f_files and info.f_favail < 1000:
        raise RuntimeError(f"{volume} has fewer than 1,000 inodes free")


def git(view: Path, *args: str) -> str:
    # Readers share an index. A detached repack could still remove loose
    # objects during the next checkpoint after every commit has returned.
    command = ["git", "--no-optional-locks", "-c", "maintenance.auto=false", *args]
    env = os.environ | {
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_AUTHOR_NAME": "Bench",
        "GIT_AUTHOR_EMAIL": "bench@localhost",
        "GIT_COMMITTER_NAME": "Bench",
        "GIT_COMMITTER_EMAIL": "bench@localhost",
        "GIT_AUTHOR_DATE": "2000-01-01T00:00:00Z",
        "GIT_COMMITTER_DATE": "2000-01-01T00:00:00Z",
    }
    result = subprocess.run(command, cwd=view, env=env, check=True, capture_output=True, text=True)
    return result.stdout


def status(view: Path, agent: int) -> None:
    path = f"a{agent}/value.h"
    if f" M {path}" not in git(view, "status", "--porcelain=v1", "-uno").splitlines():
        raise RuntimeError(f"Git did not see the edit to {path}")


def commit(view: Path, agent: int, version: int, index: threading.Lock) -> None:
    # A shared view has one Git index. Include the queue for that index in the latency.
    with index:
        git(view, "commit", "-qm", f"agent {agent} step {version}", "--only", "--", f"a{agent}")


def header(agent: int, version: int) -> str:
    return f"#define AGENT_ID {agent}\n#define AGENT_VALUE {version}\n"


def edit(view: Path, agent: int, version: int, config: Comparison) -> None:
    folder = view / f"a{agent}"
    rng = random.Random((agent << 32) + version)
    for i in range(config.edits):
        data = header(agent, version).encode() if i == 0 else rng.randbytes(config.file_bytes)
        tmp = folder / ".new"
        tmp.write_bytes(data)
        tmp.replace(folder / ("value.h" if i == 0 else f"file-{i}"))


def seed(path: Path, config: Comparison, trial: Trial) -> None:
    """All inputs are local. The history test keeps the tree small as depth grows."""
    if trial.workload != "history":
        files = config.branch_files if trial.workload == "branch" else config.project_files
        assert files is not None
        rng = random.Random(0)
        for i in range(files):
            if i % 256 == 0:
                space_check(path, config)
                folder = path / f"group-{i // 256}"
                folder.mkdir()
            (folder / f"file-{i}").write_bytes(rng.randbytes(config.file_bytes))
    if trial.workload == "branch":
        return
    for agent in range(trial.agents):
        (path / f"a{agent}").mkdir()
        edit(path, agent, 0, config)
    if trial.workload == "project":
        (path / "target").mkdir()
        (path / ".gitignore").write_text("/target/\n")
        (path / "main.c").write_text(MAIN_C)
        git(path, "init", "-q", "-b", "main")
        git(path, "add", "-A")
        git(path, "commit", "-qm", "base")


def burst[T](
    pool: ThreadPoolExecutor, agents: int, action: Callable[[int], T]
) -> tuple[list[T], float]:
    """Release one worker per agent together. Include the slowest worker in elapsed time."""
    gate = threading.Barrier(agents, timeout=60)

    def run(agent: int) -> tuple[T, float, float]:
        gate.wait()
        start = time.perf_counter()
        return action(agent), start, time.perf_counter()

    results = list(pool.map(run, range(agents)))
    elapsed = max(end for _, _, end in results) - min(start for _, start, _ in results)
    return [value for value, _, _ in results], elapsed


def checkpoint_burst(
    pool: ThreadPoolExecutor,
    made: Candidate,
    views: list[str],
    trial: Trial,
    step: int,
    depth: int | None = None,
) -> tuple[list[Checkpoint], list[Observation]]:
    requests = trial.checkpoint_requests
    saved, elapsed = burst(pool, requests, lambda agent: made.checkpoint(views[agent]))
    if len({item.path for item in saved}) != requests:
        raise RuntimeError("concurrent checkpoints returned a duplicate ID")
    fields = trial.model_dump()
    fields.update(step=step, depth=depth)
    samples = [
        Observation(**fields, metric="burst throughput", unit="ops/s", value=requests / elapsed)
    ]
    for agent, checkpoint in enumerate(saved):
        values = {"checkpoint": checkpoint.seconds}
        if isinstance(made, DaemonViews):
            values["next request after checkpoint"] = checkpoint.background_seconds
        for metric, seconds in values.items():
            samples.append(
                Observation(**fields, agent=agent, metric=metric, unit="ms", value=seconds * 1000)
            )
    return saved, samples


def project(
    made: Candidate, trial: Trial, config: Comparison, workspace: Workspace
) -> Iterator[Observation]:
    fields = trial.model_dump()
    shared = trial.layout != "independent"
    views = ["shared" if shared else f"v{i}" for i in range(trial.agents)]
    places = {name: made.open(name) for name in dict.fromkeys(views)}
    paths = [places[name] for name in views]
    indexes = {view: threading.Lock() for view in places.values()}
    control = isinstance(made, PlainDirectory)
    if control:
        # Settle fixture copies before compiling. Each view has its own Git index and target.
        made.flush()

    def build(agent: int) -> None:
        command = ["cc", "-O2", "-include", f"a{agent}/value.h", "main.c", "-o", f"target/t{agent}"]
        workspace.run(paths[agent], command, jobs=1)

    first: Checkpoint | None = None
    with ThreadPoolExecutor(trial.agents) as pool:
        for step in range(config.steps):
            space_check(made.root, config)
            version = step + 1
            tasks: dict[str, Callable[[int], None]] = {
                "edit": lambda a, v=version: edit(paths[a], a, v, config),
                "git status": lambda a: status(paths[a], a),
                "build": build,
                "test": lambda a, v=version: workspace.run(
                    paths[a], [f"target/t{a}", str(a), str(v)], 1
                ),
                "git commit with index wait": lambda a, v=version: commit(
                    paths[a], a, v, indexes[paths[a]]
                ),
            }
            for metric, task in tasks.items():
                if control and metric not in {"build", "test"}:
                    # Keep the same edits and Git state between builds on both paths.
                    burst(pool, trial.agents, task)
                    continue
                times, _ = burst(pool, trial.agents, lambda a, task=task: timed(lambda: task(a)))
                for agent, seconds in enumerate(times):
                    yield Observation(
                        **fields,
                        agent=agent,
                        step=step,
                        metric=metric,
                        unit="ms",
                        value=seconds * 1000,
                    )
            if not control:
                saved, samples = checkpoint_burst(pool, made, views, trial, step)
                yield from samples
                first = first or saved[0]

    if control:
        return
    assert first is not None
    # An early state must survive later edits. Restoring must discard the executable.
    restored = made.restore(first, "restored")
    for agent in range(trial.agents):
        expected = 1 if shared or agent == 0 else 0
        if (restored / f"a{agent}/value.h").read_text() != header(agent, expected):
            raise RuntimeError(f"agent {agent} was restored with the wrong version")
    if (restored / "target").exists() and any((restored / "target").iterdir()):
        raise RuntimeError("a checkpoint retained build output")
    commits = trial.agents if shared else 1
    if int(git(restored, "rev-list", "--count", "HEAD")) != 1 + commits:
        raise RuntimeError("restored Git history lost or gained commits")
    if git(restored, "status", "--porcelain"):
        raise RuntimeError("restored files do not match the checkpoint's Git index")
    git(restored, "fsck", "--no-progress")


def branch(made: Candidate, trial: Trial, config: Comparison) -> Iterator[Observation]:
    fields = trial.model_dump()
    parent = made.open("parent")
    first = Path("group-0/file-0")
    (parent / first).write_bytes(b"before")
    begin = time.perf_counter()
    child = made.branch("parent", "child")
    elapsed = time.perf_counter() - begin
    made.drain()
    yield Observation(**fields, metric="branch", unit="ms", value=elapsed * 1000)
    saved = made.checkpoint("child")
    yield Observation(**fields, metric="checkpoint", unit="ms", value=saved.seconds * 1000)
    (child / first).write_bytes(b"after")
    begin = time.perf_counter()
    old = made.restore(saved, "old")
    elapsed = time.perf_counter() - begin
    yield Observation(**fields, metric="restore", unit="ms", value=elapsed * 1000)
    if (parent / first).read_bytes() != b"before" or (old / first).read_bytes() != b"before":
        raise RuntimeError("branch changed its parent or checkpoint")
    if sum(len(files) for _, _, files in os.walk(old)) != config.branch_files:
        raise RuntimeError("restored branch lost or gained files")


def history(
    made: DaemonViews, trial: Trial, config: Comparison, log: Callable[[str], None]
) -> Iterator[Observation]:
    assert config.history is not None
    shared = made.open("shared")
    names = ["shared"] * trial.agents
    retained = 0
    earliest: Checkpoint | None = None
    with ThreadPoolExecutor(trial.agents) as pool:
        for depth in config.history.depths:
            log(f"{trial.backend} growing history from {retained} to {depth}")
            while retained < depth:
                if retained % 64 == 0:
                    space_check(made.root, config)
                edit(shared, retained % trial.agents, retained + 1, config)
                item = made.checkpoint("shared")
                earliest = earliest or item
                retained += 1
                if retained % 500 == 0:
                    log(f"{trial.backend} retained {retained} checkpoints")
            if len(made.daemon.call("checkpoints", view="shared")) != depth:
                raise RuntimeError(f"expected exactly {depth} retained checkpoints")
            for step in range(config.history.steps):
                space_check(made.root, config)
                burst(pool, trial.agents, lambda a, n=retained + 1: edit(shared, a, n, config))
                saved, samples = checkpoint_burst(pool, made, names, trial, step, depth)
                yield from samples
                earliest = earliest or min(saved, key=lambda item: int(item.path.name))
                retained += trial.agents
    assert earliest is not None
    if len(made.daemon.call("checkpoints", view="shared")) != retained:
        raise RuntimeError(f"expected exactly {retained} retained checkpoints")
    restored = made.restore(earliest, "old")
    if (restored / "a0/value.h").read_text() != header(0, 1):
        raise RuntimeError("the earliest retained checkpoint no longer restores")
