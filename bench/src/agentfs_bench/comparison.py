"""Configuration and observations shared by storage comparison runs."""

import math
import tomllib
from collections import defaultdict
from pathlib import Path
from statistics import fmean
from typing import Annotated, Literal, Self

from pydantic import Field, NonNegativeInt, PositiveInt, model_validator

from agentfs_bench.config import Options

Agents = Annotated[int, Field(ge=1, le=64)]
Layout = Literal["independent", "shared", "shared-once"]
SAMPLE_SECONDS = 0.05
BURST_METRICS = {"checkpoint", "next request after checkpoint", "burst throughput"}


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
    branch_files: PositiveInt | None = None
    edits: PositiveInt
    file_bytes: int = Field(ge=64, le=1024 * 1024)
    reserve_mib: PositiveInt
    history: HistoryRun | None = None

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

    @property
    def checkpoint_requests(self) -> int:
        return 1 if self.layout == "shared-once" else self.agents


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
    values = [fmean(ordered), *ranks]
    return " / ".join(f"{number:.3f}" for number in values) + f" ({len(ordered)})"


class Summary:
    def __init__(self, build_controls: dict[str, str] | None = None) -> None:
        self.rows: dict[tuple[str, str], dict[str, list[float]]] = defaultdict(
            lambda: defaultdict(list)
        )
        self.backends: list[str] = []
        self.build_controls = build_controls or {}

    def add(self, sample: Observation) -> None:
        if sample.backend not in self.backends:
            self.backends.append(sample.backend)
        group = f"{sample.workload}, {sample.agents} agents, {sample.layout}"
        if sample.depth is not None:
            group += f", {sample.depth} retained at start"
        if sample.metric == "burst throughput":
            # One observation per round, through the last change-log drain.
            if sample.value <= 0:
                raise ValueError("checkpoint throughput must be positive")
            elapsed_ms = 1000 * sample.checkpoint_requests / sample.value
            self.rows[group, "checkpoint round (ms)"][sample.backend].append(elapsed_ms)
        labels = [sample.metric]
        if sample.metric in BURST_METRICS and sample.step is not None:
            phase = "first burst" if sample.step == 0 else "later bursts"
            labels.append(f"{sample.metric}, {phase}")
        for label in labels:
            key = group, f"{label} ({sample.unit})"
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
            "Cells show arithmetic mean / p50 / p95 / p99 (sample count), or the only observation. "
            "Ranks use the next whole sample. For fewer than 100 samples p99 is the maximum. "
            "A blank cell means this case did not run for that backend.",
            "",
            "The project runs Git status, compiles C, executes the result and commits each "
            "agent's paths. Commits queue per Git index. All writers finish before checkpointing. "
            "Shared-once issues one checkpoint for all agents. Other layouts issue one per agent. "
            "A checkpoint round extends through the final drain. "
            "The history run grows a single shared view without dropping checkpoints. "
            "Each repeat and history depth starts with a first burst (step 0). Later bursts "
            "cover the remaining steps. Caches can be warm even on the first burst.",
            "",
            "Plain directory controls use separate file copies on the same filesystem. "
            "They run the same edits and Git commands and time only builds and executable tests. "
            "Build overhead is the percentage change in mean build time from that filesystem's "
            "control at the same agent count and layout. Negative values mean faster builds.",
            "",
            "Daemon checkpoint time ends at the reply. The next request on that connection "
            "includes the wait for the change log to drain. Burst throughput includes that wait. "
            "Native snapshot and reflink times come from bench-driver. "
            "A dm-thin measurement includes device-mapper tools on loop devices backed by XFS. "
            "Branch, restore and burst times include client overhead.",
            "",
            "Disk figures use the outer guest filesystem after flushing. Setup covers the "
            "fixture and backend initialization. Trial growth includes live views, builds, "
            "checkpoints and the restored view. Total growth adds setup and trial growth. "
            "Space uses MiB. Host write traffic is unmeasured.",
            "",
            "A fresh cgroup counts each trial's new memory charges, including child processes. "
            f"Samples every {SAMPLE_SECONDS * 1000:g} ms can miss brief peaks. Growth is "
            "peak minus start. Anonymous and file-backed memory can peak at different times. "
            "Shared cache pages can remain charged elsewhere. CPU and wall seconds cover "
            "the workload through restore verification, excluding setup, final flush and cleanup. "
            "See config.toml, system.json and results.jsonl.",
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
            if metric == "build (ms)" and self.build_controls:
                overhead: list[str] = []
                for backend in self.backends:
                    baseline = row.get(self.build_controls.get(backend, ""), [])
                    samples = row.get(backend, [])
                    # Partial runs can have an extra repeat for just one side of a pair.
                    if baseline and len(samples) == len(baseline) and fmean(baseline) > 0:
                        delta = 100 * (fmean(samples) / fmean(baseline) - 1)
                        overhead.append(f"{delta:+.2f}")
                    else:
                        overhead.append("")
                lines.append(f"| mean build overhead (%) | {' | '.join(overhead)} |")
        pending = path.with_suffix(".new")
        pending.write_text("\n".join(lines) + "\n")
        pending.replace(path)
