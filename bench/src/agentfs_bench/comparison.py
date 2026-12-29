"""Configuration and observations shared by storage comparison runs."""

import math
import tomllib
from collections import defaultdict
from pathlib import Path
from typing import Annotated, Literal, Self

from pydantic import Field, NonNegativeInt, PositiveInt, model_validator

from agentfs_bench.config import Options

Agents = Annotated[int, Field(ge=1, le=64)]
Layout = Literal["independent", "shared"]


class HistoryRun(Options):
    agents: Agents
    depths: list[NonNegativeInt] = Field(min_length=1)
    steps: PositiveInt

    @model_validator(mode="after")
    def disjoint_windows(self) -> Self:
        for first, second in zip(self.depths, self.depths[1:], strict=False):
            if first + self.agents * self.steps > second:
                raise ValueError("history windows overlap or are out of order")
        return self


class Comparison(Options):
    backends: list[str] | None = Field(default=None, min_length=1)
    agents: list[Agents] = Field(min_length=1)
    layouts: list[Layout] = Field(min_length=1)
    repeats: PositiveInt
    steps: PositiveInt
    project_files: NonNegativeInt
    branch_files: PositiveInt
    edits: PositiveInt
    file_bytes: int = Field(ge=64, le=1024 * 1024)
    reserve_mib: PositiveInt
    history: HistoryRun

    @model_validator(mode="after")
    def unique_trials(self) -> Self:
        if self.backends and len(set(self.backends)) != len(self.backends):
            raise ValueError("a backend may appear only once")
        if len(set(self.agents)) != len(self.agents) or len(set(self.layouts)) != len(self.layouts):
            raise ValueError("use repeats instead of duplicate agent counts or layouts")
        return self

    @classmethod
    def load(cls, path: Path) -> Self:
        return cls.model_validate(tomllib.loads(path.read_text()))


class Trial(Options):
    backend: str
    workload: Literal["project", "branch", "history"]
    agents: Agents
    layout: Layout
    repeat: PositiveInt


class Observation(Trial):
    metric: str
    unit: Literal["ms", "s", "MiB", "ops/s"]
    value: float = Field(allow_inf_nan=False)
    agent: NonNegativeInt | None = None
    step: NonNegativeInt | None = None
    # Checkpoints already present at the start of a timed history window.
    depth: NonNegativeInt | None = None


def distribution(values: list[float]) -> str:
    """Nearest ranks stay inside the sample, including for one observation."""
    ordered = sorted(values)
    if len(ordered) == 1:
        return f"{ordered[0]:.3f}"
    ranks = [ordered[math.ceil(len(ordered) * p / 100) - 1] for p in (50, 95, 99)]
    return " / ".join(f"{number:.3f}" for number in ranks) + f" ({len(ordered)})"


class Summary:
    def __init__(self) -> None:
        self.rows: dict[tuple[str, str], dict[str, list[float]]] = defaultdict(
            lambda: defaultdict(list)
        )
        self.backends: list[str] = []

    def add(self, sample: Observation) -> None:
        if sample.backend not in self.backends:
            self.backends.append(sample.backend)
        group = f"{sample.workload}, {sample.agents} agents, {sample.layout}"
        if sample.depth is not None:
            group += f", {sample.depth} retained at start"
        key = group, f"{sample.metric} ({sample.unit})"
        self.rows[key][sample.backend].append(sample.value)

    def write(self, path: Path, host: str, *, complete: bool) -> None:
        lines = [
            "# Storage comparison",
            "",
            "Complete."
            if complete
            else "**Incomplete run.** Check run.log before using these rows.",
            "",
            host,
            "",
            "Cells show p50 / p95 / p99 (sample count), or the only observation. "
            "Ranks use the next whole sample. For fewer than 100 samples p99 is the maximum. "
            "A blank cell means this case did not run for that backend.",
            "",
            "The project runs Git status, compiles C, executes the result and commits each "
            "agent's paths. Commits queue per Git index. All writers finish before checkpointing. "
            "The history run grows a single shared view without dropping checkpoints.",
            "",
            "Daemon checkpoint time ends at the reply. The next request on that connection "
            "also waits for the change log. Native checkpoint time comes from bench-driver. "
            "A dm-thin measurement includes device-mapper tools on loop devices backed by XFS. "
            "Branch, restore and burst times include client overhead.",
            "",
            "Disk usage is the difference in filesystem allocation after flushing. CPU time and "
            "sampled memory cover the benchmark cgroup, including child processes and file cache. "
            "Compare within this run. See config.toml, system.json and results.jsonl.",
        ]
        current = ""
        for (group, metric), row in self.rows.items():
            if group != current:
                current = group
                lines += [
                    "",
                    f"## {group}",
                    "",
                    f"| Metric | {' | '.join(self.backends)} |",
                    "| --- |" + " ---: |" * len(self.backends),
                ]
            cells = [distribution(row[key]) if key in row else "" for key in self.backends]
            lines.append(f"| {metric} | {' | '.join(cells)} |")
        pending = path.with_suffix(".new")
        pending.write_text("\n".join(lines) + "\n")
        pending.replace(path)
