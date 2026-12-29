"""Compare warm Cargo and TypeScript/Vite builds in AgentFS views and private copies."""

import argparse
import json
import os
import platform
import shutil
import subprocess
import tempfile
import tomllib
from collections.abc import Sequence
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path
from statistics import fmean

from agentfs_bench.__main__ import Log
from agentfs_bench.candidates import DaemonViews, PlainDirectory
from agentfs_bench.compare import heartbeat, mount_info, scratch, trial_group
from agentfs_bench.compare_workloads import burst
from agentfs_bench.config import Options
from agentfs_bench.sources import BENCH, CACHE, PROJECTS, Project, Workspace
from agentfs_bench.workloads import timed

MOUNTS = {"btrfs": Path("/store"), "xfs": Path("/xfs")}
RESERVE = 4 << 30
TIMEOUT = "240s"


class Trial(Options):
    project: str
    filesystem: str
    agents: int
    backend: str
    repeat: int


class Batch(Trial):
    step: int
    seconds: list[float]
    wall_seconds: float


def give_to_builder(path: Path) -> None:
    subprocess.run(["chown", "-hR", "dev:users", path], check=True)


def versions(projects: list[str]) -> dict[str, str]:
    # The local fixture cache can outlive a change to the pinned toolchain.
    versions = {}
    if "rust" in projects:
        manifest = tomllib.loads((CACHE / "rust/Cargo.toml").read_text())
        versions["ripgrep"] = manifest["package"]["version"]
        for tool in ("rustc", "cargo"):
            versions[tool] = subprocess.check_output([tool, "--version"], text=True).strip()
    if "web" in projects:
        versions["node"] = subprocess.check_output(["node", "--version"], text=True).strip()
        for package in ("vite", "typescript"):
            path = CACHE / "web/node_modules" / package / "package.json"
            versions[package] = json.loads(path.read_text())["version"]
    return versions


def command(project: Project) -> Sequence[str]:
    if project.name == "web":
        return project.command
    # Collect Cargo's dependency freshness decisions for verification outside the timer.
    return (
        "sh",
        "-ec",
        'mkdir -p target; exec "$@" --message-format=json >target/agentfs-build.json',
        "build",
        *project.command,
    )


def edit(project: Project, view: Path, original: str, agent: int, step: int) -> str:
    if project.name == "rust":
        change = project.line.format(agent=agent, step=step)
        marker = change.strip()
    else:
        # An unused export disappears during tree shaking. Keep the edit in the bundle.
        marker = f"agentfs-{agent}-{step}-built"
        change = f'document.documentElement.dataset.agentfs = "{marker}";\n'
    (view / project.edit).write_text(original + "\n" + change)
    return marker


def verify(project: Project, view: Path, marker: str, measured: bool) -> None:
    if project.name == "web":
        assets = view / "dist/assets"
        index = (view / "dist/index.html").read_text()
        scripts = (p for p in assets.glob("*.js") if p.name in index)
        if not any(marker.encode() in p.read_bytes() for p in scripts):
            raise RuntimeError(f"missing {marker} in the published Vite bundle")
        return
    log = (view / "target/agentfs-build.json").read_text()
    rebuilt = [
        row["target"]["name"]
        for row in map(json.loads, log.splitlines())
        if row["reason"] == "compiler-artifact" and not row["fresh"]
    ]
    if "rg" not in rebuilt or (measured and rebuilt != ["rg"]):
        raise RuntimeError(f"expected only the edited ripgrep binary to rebuild, got {rebuilt}")
    subprocess.run(
        ["target/debug/rg", "-Fq", "--", marker, project.edit],
        cwd=view,
        check=True,
        timeout=10,
        user="dev",
        group="users",
        extra_groups=[],
    )


def measure(
    project: Project,
    workspace: Workspace,
    builder: list[str],
    views: list[Path],
    steps: int,
    log: Log,
) -> list[tuple[list[float], float]]:
    original = (views[0] / project.edit).read_text()

    def build(agent: int) -> float:
        return timed(lambda: workspace.run(views[agent], [*builder, *command(project)], 1))

    measured: list[tuple[list[float], float]] = []
    with ThreadPoolExecutor(len(views)) as pool:
        for step in range(steps + 1):
            markers = [edit(project, view, original, i, step) for i, view in enumerate(views)]
            subprocess.run(["sync", "-f", views[0]], check=True)
            durations, elapsed = burst(pool, len(views), build)
            for view, marker in zip(views, markers, strict=True):
                verify(project, view, marker, measured=step > 0)
            if step:
                measured.append((durations, elapsed))
            phase = f"step {step}" if step else "warmup"
            log(f"{phase} in {elapsed:.2f}s, verified all outputs")
    return measured


def run_trial(
    trial: Trial, seed: Path, workspace: Workspace, builder: list[str], steps: int, log: Log
) -> list[Batch]:
    project = PROJECTS[trial.project]
    root = MOUNTS[trial.filesystem]
    backend = {c.name: c for c in (DaemonViews, PlainDirectory)}[trial.backend]
    label = (
        f"{trial.filesystem} {trial.project} {trial.agents} agents "
        f"{trial.backend} repeat {trial.repeat}"
    )
    log(label)
    with (
        heartbeat(log, label),
        trial_group() as group,
        scratch(root, trial.filesystem) as volume,
    ):
        made = backend(volume, project.build_dirs)
        try:
            made.load(seed)
            if isinstance(made, DaemonViews):
                give_to_builder(made.daemon.view())
            views = [made.open(f"a{i}") for i in range(trial.agents)]
            results = measure(project, workspace, builder, views, steps, log)
        finally:
            made.close()
        peak = int((group / "memory.peak").read_text())
        events = (group / "memory.events").read_text().splitlines()
        if any(int(e.split()[1]) for e in events if e.startswith("oom")):
            raise RuntimeError(f"out of memory in {label}")
        log(f"trial peak {peak >> 20} MiB including file cache")
    return [
        Batch(**trial.model_dump(), step=step, seconds=seconds, wall_seconds=wall)
        for step, (seconds, wall) in enumerate(results, 1)
    ]


def trials(name: str, fs: str, counts: list[int], repeats: int) -> list[Trial]:
    plan = []
    for count in counts:
        for repeat in range(1, repeats + 1):
            # Alternate which member of each pair sees the warmer caches.
            order = [PlainDirectory.name, DaemonViews.name]
            if (repeat + int(fs == "xfs")) % 2 == 0:
                order.reverse()
            for backend in order:
                plan.append(
                    Trial(project=name, filesystem=fs, agents=count, backend=backend, repeat=repeat)
                )
    return plan


def report(out: Path, batches: list[Batch]) -> None:
    lines = [
        "# Warm builds in independent views",
        "",
        "Seconds per build and per parallel batch, arithmetic means. "
        "Delta compares mean build time to a private copy on the same filesystem.",
        "",
        "| Project | Store | Agents | Builds per backend | Plain | Daemon | Delta | "
        "Plain batch | Daemon batch |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for name, fs, n in sorted({(b.project, b.filesystem, b.agents) for b in batches}):
        group = [b for b in batches if (b.project, b.filesystem, b.agents) == (name, fs, n)]
        plain = [b for b in group if b.backend == PlainDirectory.name]
        daemon = [b for b in group if b.backend == DaemonViews.name]
        if [(b.repeat, b.step) for b in plain] != [(b.repeat, b.step) for b in daemon]:
            raise RuntimeError("unpaired build measurements")
        p, d = (fmean(t for b in rows for t in b.seconds) for rows in (plain, daemon))
        pw, dw = (fmean(b.wall_seconds for b in rows) for rows in (plain, daemon))
        lines.append(
            f"| {name} | {fs} | {n} | {n * len(plain)} | {p:.3f} | {d:.3f} | "
            f"{(d / p - 1) * 100:+.1f}% | {pw:.3f} | {dw:.3f} |"
        )
    (out / "report.md").write_text("\n".join(lines) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--agents", nargs="+", type=int, choices=range(1, 17), default=[8, 16])
    parser.add_argument("--projects", nargs="+", choices=PROJECTS, default=list(PROJECTS))
    parser.add_argument("--steps", type=int, default=2)
    parser.add_argument("--repeats", type=int, default=2)
    args = parser.parse_args()
    if min(args.steps, args.repeats) < 1 or any(
        len(seq) != len(set(seq)) for seq in (args.agents, args.projects)
    ):
        parser.error("use positive steps and repeats, distinct projects and agent counts")
    metadata = {
        "options": vars(args),
        "versions": versions(args.projects),
        "mounts": {name: mount_info(path, name) for name, path in MOUNTS.items()},
        "kernel": platform.release(),
        "cpus": os.cpu_count(),
        "memory": Path("/proc/meminfo").read_text().splitlines()[0],
    }
    out = BENCH / "results" / f"{datetime.now():%Y-%m-%d-%H%M%S-%f}-builds"
    out.mkdir(parents=True)
    log = Log(out / "run.log")
    log(f"Warm builds in {out}")
    batches: list[Batch] = []
    with (
        tempfile.TemporaryDirectory(dir="/run", prefix="agentfs-builds-") as private,
        (out / "results.jsonl").open("x") as raw,
    ):
        # Every agent sees the same absolute paths in its own mount namespace.
        target = Path(private)
        target.chmod(0o711)
        workspace = Workspace(target)
        cargo = target / "cargo"
        if "rust" in args.projects:
            shutil.copytree(CACHE / "cargo", cargo, symlinks=True)
            give_to_builder(cargo)
        builder = [
            "setpriv",
            "--reuid=dev",
            "--regid=users",
            "--clear-groups",
            "--no-new-privs",
            "env",
            "HOME=/home/dev",
            f"CARGO_HOME={cargo}",
            "CARGO_PROFILE_DEV_DEBUG=0",
            "RAYON_NUM_THREADS=1",
            "GOMAXPROCS=1",
            "timeout",
            "-k",
            "10s",
            TIMEOUT,
        ]
        (out / "system.json").write_text(
            json.dumps(metadata | {"builder": builder}, indent=2) + "\n"
        )
        for name in args.projects:
            project = PROJECTS[name]
            for fs, root in MOUNTS.items():
                with scratch(root, fs) as origin:
                    seed = origin / name
                    label = f"{fs} {name} seed"
                    log(label)
                    with heartbeat(log, label):
                        shutil.copytree(CACHE / name, seed, symlinks=True)
                        give_to_builder(seed)
                        workspace.run(seed, [*builder, *command(project)], os.cpu_count() or 1)
                        size = int(
                            subprocess.check_output(["du", "-sb", "--count-links", seed]).split()[0]
                        )
                        log(f"built source {size >> 20} MiB")
                    for trial in trials(name, fs, args.agents, args.repeats):
                        # Budget a private copy and new artifacts for every agent.
                        free = shutil.disk_usage(root).free
                        if free < RESERVE + (trial.agents + 1) * (size + (128 << 20)):
                            raise RuntimeError(f"insufficient free space on {root}")
                        verified = run_trial(trial, seed, workspace, builder, args.steps, log)
                        for batch in verified:
                            raw.write(batch.model_dump_json() + "\n")
                        raw.flush()
                        os.fsync(raw.fileno())
                        batches.extend(verified)
    report(out, batches)
    log("All paired build trials passed their checks")


if __name__ == "__main__":
    main()
