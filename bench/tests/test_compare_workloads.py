"""Unprivileged checks for the storage workload and the trial matrix."""

import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from agentfs_bench.candidates import PlainDirectory
from agentfs_bench.compare import (
    BACKENDS,
    CONTROLS,
    MIB,
    memory,
    peak_memory,
    select,
    space_metrics,
    trials,
    verified_batch,
)
from agentfs_bench.compare_workloads import burst, commit, edit, git, seed, status
from agentfs_bench.comparison import Comparison, Observation, Summary, Trial

PROFILE = Path(__file__).parents[1] / "compare-quick.toml"


def test_every_backend_gets_identical_trials() -> None:
    config = Comparison.load(PROFILE)
    plan = list(trials(config, BACKENDS))
    for name in BACKENDS:
        projects = [t for t in plan if t.backend == name and t.workload == "project"]
        assert {(t.agents, t.layout) for t in projects} == {
            (n, layout) for n in config.agents for layout in config.layouts
        }
        assert len(projects) == len(config.agents) * len(config.layouts) * config.repeats
    histories = [t for t in plan if t.workload == "history"]
    assert {t.backend for t in histories} == {"Btrfs daemon", "XFS daemon"}


def test_coordinated_capture_counts_requests_and_round_time() -> None:
    config = Comparison.load(PROFILE.with_name("compare-shared.toml"))
    plan = list(trials(config, select(config, dm_thin=False, dm_only=False)))
    assert len(plan) == 2 * 2 * 2 * config.repeats
    assert {t.workload for t in plan} == {"project"}
    assert {t.layout for t in plan} == {"shared", "shared-once"}
    for trial in plan:
        requests = 1 if trial.layout == "shared-once" else trial.agents
        assert trial.checkpoint_requests == requests
        summary = Summary()
        summary.add(
            Observation(
                **trial.model_dump(),
                step=0,
                metric="burst throughput",
                unit="ops/s",
                value=2 * requests,
            )
        )
        group = f"project, {trial.agents} agents, {trial.layout}"
        assert summary.rows[group, "checkpoint round (ms)"][trial.backend] == [500]
        with pytest.raises(ValueError, match="throughput"):
            summary.add(
                Observation(**trial.model_dump(), metric="burst throughput", unit="ops/s", value=0)
            )


def test_directory_controls_only_run_the_project_and_keep_independent_files(tmp_path: Path) -> None:
    config = Comparison.load(PROFILE)
    controls = select(config, dm_thin=False, dm_only=False, controls_only=True)
    assert set(controls) == set(CONTROLS.values())
    plan = list(trials(config, controls))
    assert len(plan) == len(controls) * len(config.agents) * len(config.layouts) * config.repeats
    assert all(t.workload == "project" for t in plan)
    source = tmp_path / "base"
    source.mkdir()
    seed(source, config, plan[0])
    made = PlainDirectory(tmp_path)
    try:
        made.load(source)
        left, right = made.open("left"), made.open("right")
        edit(left, 0, 1, config)
        status(left, 0)
        for clean in [right, source]:
            assert not git(clean, "status", "--porcelain=v1")
            assert not (left / "main.c").samefile(clean / "main.c")
    finally:
        made.close()


def test_concurrent_edits_keep_the_same_git_base_for_every_backend(tmp_path: Path) -> None:
    config = Comparison.load(PROFILE)
    trial = Trial(backend="fixture", workload="project", layout="shared", agents=4, repeat=1)
    left, right = tmp_path / "left", tmp_path / "right"
    for folder in (left, right):
        folder.mkdir()
        seed(folder, config, trial)
    assert git(left, "rev-parse", "HEAD") == git(right, "rev-parse", "HEAD")

    def writer(agent: int) -> int:
        edit(left, agent, 7, config)
        return threading.get_ident()

    with ThreadPoolExecutor(trial.agents) as pool:
        workers, elapsed = burst(pool, trial.agents, writer)
    assert len(set(workers)) == trial.agents
    assert elapsed > 0
    for agent in range(trial.agents):
        status(left, agent)
    assert not git(right, "status", "--porcelain")
    assert len(git(left, "diff", "--name-only").splitlines()) == config.edits * trial.agents
    index = threading.Lock()
    with ThreadPoolExecutor(trial.agents) as pool:
        burst(pool, trial.agents, lambda a: commit(left, a, 7, index))
    assert int(git(left, "rev-list", "--count", "HEAD")) == 1 + trial.agents
    assert not git(left, "status", "--porcelain")
    git(left, "fsck", "--no-progress")
    for agent in range(trial.agents):
        names = git(left, "log", "--pretty=%s", "--", f"a{agent}").splitlines()
        assert names == [f"agent {agent} step 7", "base"]


def test_commits_leave_no_background_git_writer(tmp_path: Path) -> None:
    config = Comparison.load(PROFILE)
    trial = Trial(backend="XFS daemon", workload="project", agents=1, layout="shared", repeat=1)
    seed(tmp_path, config, trial)
    # Trigger packing at every commit. Run it in the foreground so the check
    # would catch a new pack without racing a detached Git process.
    git(tmp_path, "config", "maintenance.gc.enabled", "false")
    git(tmp_path, "config", "maintenance.loose-objects.enabled", "true")
    git(tmp_path, "config", "maintenance.loose-objects.auto", "-1")
    git(tmp_path, "config", "maintenance.autoDetach", "false")
    edit(tmp_path, 0, 1, config)
    commit(tmp_path, 0, 1, threading.Lock())
    assert not list((tmp_path / ".git/objects/pack").glob("*.pack"))


def test_optional_block_backend_can_run_on_its_own() -> None:
    options = Comparison.load(PROFILE)
    default = select(options, dm_thin=False, dm_only=False)
    assert "XFS dm-thin" not in default
    assert set(select(options, dm_thin=True, dm_only=False)) == {*default, "XFS dm-thin"}
    profile = options.model_copy(update={"backends": ["XFS dm-thin"]})
    only = select(profile, dm_thin=False, dm_only=False)
    assert only == select(options, dm_thin=False, dm_only=True)
    assert {t.workload for t in trials(profile, only)} == {"project", "branch"}
    assert {t.backend for t in trials(profile, only)} == {"XFS dm-thin"}


def test_memory_components_keep_independent_peaks_through_last_sample(tmp_path: Path) -> None:
    current = tmp_path / "memory.current"
    stat = tmp_path / "memory.stat"
    current.write_text(str(10 * MIB))
    stat.write_text(f"anon {3 * MIB}\nfile {6 * MIB}\nkernel {MIB}\n")
    initial = memory(tmp_path)
    current.write_text(str(12 * MIB))
    stat.write_text(f"anon {10 * MIB}\nfile {MIB}\nkernel {MIB}\n")
    done = threading.Event()
    done.set()
    peak = peak_memory(tmp_path, initial, done)
    sizes = space_metrics(100 * MIB, 115 * MIB, 120 * MIB, initial, peak)
    assert sizes["trial memory at start"] == 10
    assert sizes["trial memory peak"] == 12
    assert sizes["trial memory growth"] == 2
    assert sizes["anonymous memory growth"] == 7
    assert sizes["file-backed memory growth"] == 0
    assert sizes["file-backed memory peak"] == 6
    assert sizes["disk before setup"] == 100
    assert sizes["setup allocated"] == 15
    assert sizes["trial allocated"] == 5
    assert sizes["total allocated"] == 20


def test_failed_trial_never_enters_the_raw_file_or_report(tmp_path: Path) -> None:
    path = tmp_path / "results.jsonl"
    report = Summary()
    good = Observation(
        backend="btrfs",
        workload="branch",
        agents=1,
        layout="independent",
        repeat=1,
        metric="branch",
        value=2.5,
        unit="ms",
    )
    with path.open("x") as raw:
        with verified_batch(raw, report) as batch:
            batch.append(good)
        with pytest.raises(RuntimeError, match="restore"), verified_batch(raw, report) as batch:
            batch.append(good.model_copy(update={"backend": "unverified"}))
            raise RuntimeError("restore failed")
    assert report.backends == ["btrfs"]
    assert path.read_text().splitlines() == [good.model_dump_json()]
