"""Run the benchmark: python -m agentfs_bench [--config FILE] [--out FOLDER]"""

import argparse
import os
import platform
import shutil
import subprocess
import sys
import time
from collections.abc import Iterator
from datetime import datetime
from pathlib import Path

from agentfs_bench import driver, sources, workloads
from agentfs_bench.candidates import CANDIDATES, Candidate
from agentfs_bench.config import Config, load
from agentfs_bench.report import Result, write_report


class Log:
    """Prints each step and keeps it in run.log next to the results."""

    def __init__(self, path: Path) -> None:
        self._file = path.open("a", buffering=1)

    def __call__(self, text: str) -> None:
        line = f"{datetime.now():%H:%M:%S} {text}"
        print(line, flush=True)
        self._file.write(line + "\n")


class Runner:
    def __init__(self, config: Config, volume: Path, log: Log) -> None:
        self.config, self.volume, self.log = config, volume, log
        self.workspace = sources.Workspace(volume)
        self._sources: dict[str, Path] = {}

    def source(self, name: str) -> Path:
        """Build a starting workspace on first use."""
        if name not in self._sources:
            path = self.volume / f"source-{name}"
            start = time.perf_counter()
            if name == "data":
                sources.build_data(self.config.data, path)
            else:
                sources.build_project(sources.PROJECTS[name], path, self.workspace)
            self._sources[name] = path
            self.log(f"prepared the {name} workspace in {time.perf_counter() - start:.1f} s")
        return self._sources[name]

    def cases(self) -> Iterator[tuple[str, str]]:
        """Every workload with the workspace it starts from."""
        for workload in self.config.workloads:
            match workload:
                case "build":
                    yield from ((workload, project) for project in self.config.build.projects)
                case "memory":
                    yield workload, self.config.memory.project
                case _:
                    yield workload, "data"

    def measure(self, workload: str, start: str, made: Candidate) -> Iterator[workloads.Number]:
        config, project = self.config, sources.PROJECTS.get(start)
        match workload:
            case "build" if project:
                return workloads.build(made, project, self.workspace, config, self.volume)
            case "memory" if project:
                return workloads.memory(made, self.source(start), project, config, self.volume)
            case "data":
                return workloads.data(made, config, self.volume)
            case "io":
                return workloads.io(made, config)
            case "small-files":
                return workloads.small_files(made, config)
            case "history":
                return workloads.history(made, config)
        raise ValueError(f"{workload} cannot start from {start}")

    def run(self) -> Iterator[Result]:
        for repeat in range(self.config.repeats):
            # Another order each time, so no candidate always runs on a fresh disk
            shift = repeat % len(self.config.candidates)
            order = self.config.candidates[shift:] + self.config.candidates[:shift]
            for workload, start in self.cases():
                project = sources.PROJECTS.get(start)
                for name in order:
                    source = self.source(start)
                    made = CANDIDATES[name](self.volume, project.build_dirs if project else ())
                    began = time.perf_counter()
                    try:
                        if workloads.too_slow(made, workload):
                            continue
                        made.load(source)
                        workloads.wait_for_cleanup(self.volume)
                        for metric, value, unit in self.measure(workload, start, made):
                            yield Result(
                                workload=workload,
                                start=start,
                                candidate=name,
                                repeat=repeat,
                                metric=metric,
                                value=value,
                                unit=unit,
                            )
                    finally:
                        made.close()
                        workloads.wait_for_cleanup(self.volume)
                    seconds = time.perf_counter() - began
                    self.log(f"round {repeat + 1}: {workload} ({start}) {name} {seconds:.1f} s")

    def close(self) -> None:
        for path in self._sources.values():
            driver.delete(path)


def main() -> None:
    parser = argparse.ArgumentParser(prog="agentfs_bench")
    parser.add_argument("--config", type=Path, default=sources.BENCH / "bench.toml")
    parser.add_argument("--out", type=Path, default=sources.BENCH / "results")
    args = parser.parse_args()
    config = load(args.config)
    root = Path(os.environ["AGENTFS_VOLUME"])
    kind = subprocess.run(["stat", "-fc", "%T", root], capture_output=True, text=True, check=True)
    if kind.stdout.strip() != "btrfs":
        sys.exit(f"{root} is not btrfs")

    out = args.out / f"{datetime.now():%Y-%m-%d-%H%M%S}-{args.config.stem}"
    out.mkdir(parents=True)
    shutil.copy(args.config, out / "config.toml")
    log = Log(out / "run.log")
    host = f"Linux {platform.release()}, {os.cpu_count()} CPUs"
    log(f"{host}, results in {out}")
    volume = root / f"bench-{os.getpid()}"
    volume.mkdir()
    runner = Runner(config, volume, log)
    results: list[Result] = []
    try:
        with (out / "results.jsonl").open("a", buffering=1) as lines:
            for result in runner.run():
                results.append(result)
                lines.write(result.model_dump_json() + "\n")
    finally:
        runner.close()
        shutil.rmtree(volume)
        write_report(results, config, host, out / "report.md")
    print((out / "report.md").read_text())


if __name__ == "__main__":
    main()
