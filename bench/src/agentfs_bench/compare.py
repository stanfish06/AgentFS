"""Run the Btrfs and XFS comparison in a private mount namespace inside the test VM."""

import argparse
import json
import os
import platform
import shutil
import subprocess
import tempfile
import threading
import time
from collections.abc import Callable, Generator, Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from typing import Literal, TextIO

from agentfs_bench import compare_workloads as work
from agentfs_bench import driver
from agentfs_bench.__main__ import Log
from agentfs_bench.candidates import (
    Candidate,
    DaemonViews,
    PlainDirectory,
    Snapshots,
    XfsOverlay,
    XfsReflinks,
    XfsThin,
)
from agentfs_bench.comparison import SAMPLE_SECONDS, Comparison, Observation, Summary, Trial
from agentfs_bench.sources import BENCH, Workspace

CONTROLS = {"btrfs": "Btrfs plain directory", "xfs": "XFS plain directory"}
BACKENDS: dict[str, tuple[str, type[Candidate]]] = {
    "Btrfs daemon": ("btrfs", DaemonViews),
    CONTROLS["btrfs"]: ("btrfs", PlainDirectory),
    "XFS daemon": ("xfs", DaemonViews),
    CONTROLS["xfs"]: ("xfs", PlainDirectory),
    "Btrfs snapshot": ("btrfs", Snapshots),
    "XFS reflink": ("xfs", XfsReflinks),
    "XFS overlay": ("xfs", XfsOverlay),
    "XFS dm-thin": ("xfs", XfsThin),
}
HEARTBEAT_SECONDS = 15
MIB = 1024 * 1024
CGROUPS = Path("/sys/fs/cgroup")
RUNNER = "system.slice/agentfs-run.service"


def select(
    config: Comparison, *, dm_thin: bool, dm_only: bool, controls_only: bool = False
) -> dict[str, tuple[str, type[Candidate]]]:
    names = (
        list(config.backends) if config.backends else [n for n in BACKENDS if n != "XFS dm-thin"]
    )
    unknown = set(names) - BACKENDS.keys()
    if unknown:
        raise ValueError(f"unknown backends {sorted(unknown)}, choose from {list(BACKENDS)}")
    if dm_only:
        names = ["XFS dm-thin"]
    if controls_only:
        names = list(CONTROLS.values())
    if dm_thin and "XFS dm-thin" not in names:
        names.append("XFS dm-thin")
    return {name: BACKENDS[name] for name in names}


def trials(config: Comparison, backends: dict[str, tuple[str, type[Candidate]]]) -> Iterator[Trial]:
    names = list(backends)
    for repeat in range(1, config.repeats + 1):
        # Alternate the first backend so the same one does not always pay for a cold cache.
        for i, agents in enumerate(config.agents):
            for j, layout in enumerate(config.layouts):
                shift = (i + j + repeat - 1) % len(names)
                for name in names[shift:] + names[:shift]:
                    yield Trial(
                        backend=name,
                        workload="project",
                        agents=agents,
                        layout=layout,
                        repeat=repeat,
                    )
        order = names if repeat % 2 else names[::-1]
        for name in order:
            if config.branch_files is None or backends[name][1] == PlainDirectory:
                continue
            yield Trial(
                backend=name, workload="branch", agents=1, layout="independent", repeat=repeat
            )
        for name in order:
            if config.history is not None and backends[name][1] == DaemonViews:
                yield Trial(
                    backend=name,
                    workload="history",
                    agents=config.history.agents,
                    layout="shared",
                    repeat=repeat,
                )


def mount_info(root: Path, expected: str) -> dict[str, str]:
    info = subprocess.check_output(
        [
            "findmnt",
            "--json",
            "--mountpoint",
            root,
            "--output",
            "FSTYPE,SOURCE,TARGET,OPTIONS,PROPAGATION",
        ]
    )
    mount = json.loads(info)["filesystems"][0]
    if mount["fstype"] != expected or mount["propagation"] != "private":
        raise RuntimeError(f"expected a private {expected} mount at {root}, found {mount}")
    device = Path(f"/dev/disk/by-id/virtio-agentfs-{expected}")
    if not device.is_block_device() or not device.samefile(mount["source"]):
        raise RuntimeError(f"expected the test VM's {device} at {root}, found {mount}")
    return mount


@contextmanager
def trial_group() -> Generator[Path]:
    """Charge fixture creation and every child to a new cgroup in the disposable guest."""
    if Path("/proc/self/cgroup").read_text().strip() != f"0::/{RUNNER}":
        raise RuntimeError("trial accounting requires the AgentFS test VM service")
    group = Path(tempfile.mkdtemp(prefix="agentfs-compare-", dir=CGROUPS))
    pid = str(os.getpid())
    try:
        (group / "cgroup.procs").write_text(pid)
        yield group
    finally:
        (CGROUPS / RUNNER / "cgroup.procs").write_text(pid)
        group.rmdir()


@contextmanager
def scratch(root: Path, kind: str) -> Generator[Path]:
    """Only clean up the fresh directory from this trial, after its mounts have gone."""
    parent = Path(tempfile.mkdtemp(prefix="agentfs-compare-", dir=root))
    folder = parent / "data"
    if kind == "btrfs":
        driver.create(folder)
    else:
        folder.mkdir()
    try:
        yield folder
    finally:
        if f"/{parent.name}/" in Path("/proc/self/mountinfo").read_text():
            raise RuntimeError(f"leaving {parent} in place because a mount remains")
        if kind == "btrfs":
            # Commit the whole batch now so cleanup need not wait for a periodic transaction.
            subprocess.run(
                ["btrfs", "-q", "subvolume", "delete", "--commit-after", "-R", folder], check=True
            )
            # Even after commit, space reclamation runs in the background.
            subprocess.run(["btrfs", "subvolume", "sync", root], check=True, capture_output=True)
        else:
            shutil.rmtree(folder)
        parent.rmdir()


def allocated(root: Path) -> int:
    info = os.statvfs(root)
    return (info.f_blocks - info.f_bfree) * info.f_frsize


def cpu_time(group: Path) -> float:
    stats = (group / "cpu.stat").read_text().split()
    return int(stats[stats.index("usage_usec") + 1]) / 1_000_000


def memory(group: Path) -> dict[str, int]:
    stats = dict(line.split() for line in (group / "memory.stat").read_text().splitlines())
    return {
        "trial memory": int((group / "memory.current").read_text()),
        "anonymous memory": int(stats["anon"]),
        "file-backed memory": int(stats["file"]),
    }


def peak_memory(group: Path, initial: dict[str, int], stop: threading.Event) -> dict[str, int]:
    peak = initial.copy()
    while True:
        done = stop.wait(SAMPLE_SECONDS)
        for kind, size in memory(group).items():
            peak[kind] = max(peak[kind], size)
        if done:
            return peak


def space_metrics(
    before: int, loaded: int, finished: int, initial: dict[str, int], peak: dict[str, int]
) -> dict[str, float]:
    sizes = {
        "disk before setup": before,
        "setup allocated": loaded - before,
        "trial allocated": finished - loaded,
        "total allocated": finished - before,
    }
    for kind, start in initial.items():
        sizes[f"{kind} at start"] = start
        sizes[f"{kind} peak"] = peak[kind]
        sizes[f"{kind} growth"] = peak[kind] - start
    return {metric: size / MIB for metric, size in sizes.items()}


def measure(
    trial: Trial,
    config: Comparison,
    made: Candidate,
    workspace: Workspace,
    group: Path,
    before_setup: int,
    log: Callable[[str], None],
) -> Iterator[Observation]:
    if isinstance(made, PlainDirectory):
        yield from work.project(made, trial, config, workspace)
        return
    made.flush()
    loaded = allocated(made.root)
    initial = memory(group)
    cpu = cpu_time(group)
    start = time.perf_counter()
    stop = threading.Event()
    with ThreadPoolExecutor(1) as sampler:
        peak = sampler.submit(peak_memory, group, initial, stop)
        try:
            match trial.workload:
                case "project":
                    yield from work.project(made, trial, config, workspace)
                case "branch":
                    yield from work.branch(made, trial, config)
                case "history":
                    if not isinstance(made, DaemonViews):
                        raise TypeError("retention needs a daemon")
                    yield from work.history(made, trial, config, log)
        finally:
            stop.set()
    wall_seconds = time.perf_counter() - start
    cpu_seconds = cpu_time(group) - cpu
    made.flush()
    sizes = space_metrics(before_setup, loaded, allocated(made.root), initial, peak.result())
    measurements: list[tuple[str, Literal["s", "MiB"], float]] = [
        ("trial wall", "s", wall_seconds),
        ("trial CPU", "s", cpu_seconds),
    ]
    for metric, size in sizes.items():
        measurements.append((metric, "MiB", size))
    for metric, unit, value in measurements:
        yield Observation(**trial.model_dump(), metric=metric, unit=unit, value=value)


@contextmanager
def heartbeat(log: Callable[[str], None], label: str) -> Generator[None]:
    stop = threading.Event()
    started = time.monotonic()

    def report() -> None:
        while not stop.wait(HEARTBEAT_SECONDS):
            log(f"running {label} for {time.monotonic() - started:.0f} s")

    worker = threading.Thread(target=report, daemon=True)
    worker.start()
    try:
        yield
    finally:
        stop.set()
        worker.join()


@contextmanager
def verified_batch(raw: TextIO, summary: Summary) -> Generator[list[Observation]]:
    """Publish a trial only after restore checks and mount cleanup both succeed."""
    batch: list[Observation] = []
    yield batch
    raw.write("".join(value.model_dump_json() + "\n" for value in batch))
    raw.flush()
    os.fsync(raw.fileno())
    for value in batch:
        summary.add(value)


def run(
    config: Comparison,
    backends: dict[str, tuple[str, type[Candidate]]],
    mounts: dict[str, Path],
    out: Path,
) -> None:
    log = Log(out / "run.log")
    controls = {
        name: CONTROLS[kind]
        for name, (kind, backend) in backends.items()
        if backend != PlainDirectory and CONTROLS[kind] in backends
    }
    summary = Summary(controls)
    host = f"Linux {platform.release()}, {platform.machine()}, {os.cpu_count()} CPUs."
    log(f"{host} Results in {out}")
    complete = False
    try:
        if os.geteuid() != 0 or Path("/proc/self/ns/mnt").samefile("/proc/1/ns/mnt"):
            raise RuntimeError(
                "run in the test VM as root with unshare --mount --propagation private"
            )
        devices = {kind: mount_info(root, kind) for kind, root in mounts.items()}
        system = {
            "host": host,
            "cgroup": "one fresh cgroup per trial under /sys/fs/cgroup",
            "sample_seconds": SAMPLE_SECONDS,
            "mounts": devices,
            "backends": list(backends),
            "build_controls": controls,
        }
        if "btrfs" in devices:
            options = devices["btrfs"]["options"].split(",")
            compression = next(
                (o.split("=", 1)[1] for o in options if o.startswith("compress=")), "off"
            )
            host += f" Btrfs compression is {compression}."
        (out / "system.json").write_text(json.dumps(system, indent=2) + "\n")
        for root in mounts.values():
            work.space_check(root, config)
        plan = list(trials(config, backends))
        summary.write(out / "report.md", host, complete=False)
        with (
            tempfile.TemporaryDirectory(dir="/run", prefix="agentfs-build-") as target,
            (out / "results.jsonl").open("x", buffering=1) as raw,
        ):
            workspace = Workspace(Path(target))
            for number, trial in enumerate(plan, 1):
                label = (
                    f"{number}/{len(plan)} {trial.backend}, {trial.workload}, "
                    f"{trial.agents} agents, {trial.layout}"
                )
                log(label)
                kind, backend = backends[trial.backend]
                root = mounts[kind]
                with (
                    heartbeat(log, label),
                    verified_batch(raw, summary) as batch,
                    trial_group() as group,
                    scratch(root, kind) as volume,
                ):
                    subprocess.run(["sync", "-f", root], check=True)
                    before_setup = allocated(root)
                    source = volume / "source"
                    if kind == "btrfs" and backend != PlainDirectory:
                        driver.create(source)
                    else:
                        source.mkdir()
                    work.seed(source, config, trial)
                    made = backend(volume, ["target"] if trial.workload == "project" else [])
                    try:
                        made.load(source)
                        batch.extend(
                            measure(trial, config, made, workspace, group, before_setup, log)
                        )
                    finally:
                        made.close()
                summary.write(out / "report.md", host, complete=False)
        complete = True
        log("All trials passed their checks")
    except BaseException as error:
        log(f"stopped: {error!r}")
        raise
    finally:
        summary.write(out / "report.md", host, complete=complete)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=BENCH / "compare-quick.toml")
    parser.add_argument("--btrfs", type=Path, default=Path("/store"))
    parser.add_argument("--xfs", type=Path, default=Path("/xfs"))
    parser.add_argument("--out", type=Path, default=BENCH / "results")
    parser.add_argument(
        "--plan", action="store_true", help="print the trial matrix without mounting"
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dm-thin", action="store_true", help="include XFS on a fresh dm-thin pool")
    mode.add_argument("--dm-thin-only", action="store_true", help="run only the dm-thin arm")
    mode.add_argument(
        "--controls-only", action="store_true", help="run only plain directory builds and tests"
    )
    args = parser.parse_args()
    config = Comparison.load(args.config)
    backends = select(
        config, dm_thin=args.dm_thin, dm_only=args.dm_thin_only, controls_only=args.controls_only
    )
    if args.plan:
        for trial in trials(config, backends):
            print(trial.model_dump_json())
        return
    out = args.out / f"{datetime.now():%Y-%m-%d-%H%M%S-%f}-compare"
    out.mkdir(parents=True)
    shutil.copyfile(args.config, out / "config.toml")
    mounts = {kind: getattr(args, kind) for kind, _ in backends.values()}
    run(config, backends, mounts, out)


if __name__ == "__main__":
    main()
