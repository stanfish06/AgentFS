"""Check fail-closed pool creation and mandatory resume on a device-mapper error."""

import threading
from pathlib import Path

import pytest

from agentfs_bench import thin


def test_no_pool_outside_the_disposable_vm(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(thin, "TEST_DISK", tmp_path / "missing")
    with pytest.raises(RuntimeError, match="dedicated XFS disk"):
        thin.ThinPool(tmp_path).initialize()
    assert not list(tmp_path.iterdir())


def test_snapshot_failure_resumes_the_same_origin(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    pool = thin.ThinPool(tmp_path)
    pool._active[5] = threading.Lock()
    commands: list[tuple[str, ...]] = []

    def fail_snapshot(*args: str) -> str:
        commands.append(args)
        if args[1] == "message":
            raise OSError("pool full")
        return ""

    monkeypatch.setattr(thin, "command", fail_snapshot)
    with pytest.raises(OSError, match="pool full"):
        pool.snapshot(5)
    assert commands == [
        ("dmsetup", "suspend", f"{pool.name}-5"),
        ("dmsetup", "message", pool.name, "0", "create_snap 1 5"),
        ("dmsetup", "resume", f"{pool.name}-5"),
    ]
    assert not pool._active[5].locked()
