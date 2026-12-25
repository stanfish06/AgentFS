"""Turns the results of a run into one table per workload."""

import statistics
from pathlib import Path

from pydantic import BaseModel

from agentfs_bench.config import Config


class Result(BaseModel):
    workload: str
    start: str
    candidate: str
    repeat: int
    metric: str
    value: float
    unit: str


def _number(value: float) -> str:
    return f"{value:,.0f}" if value >= 100 else f"{value:.1f}" if value >= 10 else f"{value:.2f}"


def write_report(results: list[Result], config: Config, host: str, path: Path) -> None:
    lines = [
        "# Benchmark report",
        "",
        f"{host}. {config.agents} agents, median of {config.repeats} rounds. "
        "The options are in config.toml, every single value is in results.jsonl.",
    ]
    names = list(config.candidates)
    groups: dict[tuple[str, str], dict[str, dict[str, list[float]]]] = {}
    for result in results:
        group = groups.setdefault((result.workload, result.start), {})
        metric = group.setdefault(f"{result.metric} ({result.unit})", {})
        metric.setdefault(result.candidate, []).append(result.value)
    for (workload, start), metrics in groups.items():
        lines += ["", f"## {workload}, {start} workspace", ""]
        lines += [f"| | {' | '.join(names)} |", f"| --- |{' ---: |' * len(names)}"]
        for metric, values in metrics.items():
            cells = [
                _number(statistics.median(values[name])) if name in values else "not run"
                for name in names
            ]
            lines.append(f"| {metric} | {' | '.join(cells)} |")
    path.write_text("\n".join(lines) + "\n")
