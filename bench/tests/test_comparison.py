"""Checks for the comparison that need neither a mounted volume nor root."""

import json
from pathlib import Path

import pytest
from pydantic import ValidationError

from agentfs_bench.comparison import Comparison, HistoryRun, Observation, Summary, distribution

BENCH = Path(__file__).parents[1]


@pytest.mark.parametrize("profile", ["compare.toml", "compare-quick.toml"])
def test_profiles_cover_both_placements(profile: str) -> None:
    config = Comparison.load(BENCH / profile)
    assert set(config.layouts) == {"independent", "shared"}
    assert {1, 4, 8, 16} <= set(config.agents)
    if profile == "compare.toml":
        assert config.history is not None
        assert config.history.depths[0] == 0
        assert config.history.depths[-1] >= 5000


def test_preloaded_history_never_decreases() -> None:
    with pytest.raises(ValidationError, match="overlap"):
        HistoryRun(agents=4, steps=3, depths=[0, 11])
    assert HistoryRun(agents=4, steps=3, depths=[0, 12])


def test_quantiles_do_not_extrapolate() -> None:
    assert distribution([0.0, 1.0, 8.0]) == "3.000 / 1.000 / 8.000 / 8.000 (3)"
    assert distribution(list(map(float, range(100, 0, -1)))) == (
        "50.500 / 50.000 / 95.000 / 99.000 (100)"
    )


def test_report_separates_retentions_and_marks_partial_runs(tmp_path: Path) -> None:
    report = Summary()
    for backend, depth, duration in [("btrfs", 0, 100), ("xfs", 0, 200), ("btrfs", 5000, 300)]:
        sample = Observation(
            backend=backend,
            workload="history",
            agents=8,
            layout="shared",
            repeat=1,
            metric="checkpoint",
            unit="ms",
            value=duration,
            depth=depth,
        )
        assert json.loads(sample.model_dump_json())["depth"] == depth
        report.add(sample)
    path = tmp_path / "report.md"
    report.write(path, "test VM", complete=False)
    text = path.read_text()
    assert "Incomplete run" in text
    assert "| checkpoint (ms) | 100.000 | 200.000 |" in text
    assert "5000 retained" in text and "| checkpoint (ms) | 300.000 |  |" in text


def test_burst_rows_restart_each_repeat_without_duplicating_all_samples(tmp_path: Path) -> None:
    report = Summary()
    for repeat, observations in enumerate([[9, 1, 3], [11, 5, 7]], 1):
        for step, duration in enumerate(observations):
            report.add(
                Observation(
                    backend="XFS daemon",
                    workload="project",
                    agents=1,
                    layout="shared",
                    repeat=repeat,
                    metric="checkpoint",
                    unit="ms",
                    value=duration,
                    step=step,
                )
            )
    path = tmp_path / "report.md"
    report.write(path, "test VM", complete=True)
    text = path.read_text()
    assert "| checkpoint (ms) | 6.000 / 5.000 / 11.000 / 11.000 (6) |" in text
    assert "| checkpoint, first burst (ms) | 10.000 / 9.000 / 11.000 / 11.000 (2) |" in text
    assert "| checkpoint, later bursts (ms) | 4.000 / 3.000 / 7.000 / 7.000 (4) |" in text


def test_build_overhead_pairs_the_same_filesystem_and_completed_repeats(tmp_path: Path) -> None:
    report = Summary({"xfs": "xfs control", "btrfs": "btrfs control"})
    sample = Observation(
        backend="xfs",
        workload="project",
        agents=8,
        layout="independent",
        repeat=1,
        metric="build",
        unit="ms",
        value=110,
    )
    for name, duration in [
        ("xfs", 110),
        ("btrfs", 180),
        ("xfs control", 100),
        ("btrfs control", 200),
    ]:
        report.add(sample.model_copy(update={"backend": name, "value": duration}))
    path = tmp_path / "report.md"
    report.write(path, "test VM", complete=True)
    assert "| mean build overhead (%) | +10.00 | -10.00 |  |  |" in path.read_text()
    report.add(sample.model_copy(update={"repeat": 2}))
    report.write(path, "test VM", complete=False)
    assert "| mean build overhead (%) |  | -10.00 |  |  |" in path.read_text()
