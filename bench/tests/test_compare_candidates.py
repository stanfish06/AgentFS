"""Exercise the actual XFS benchmark mechanisms in the disposable XFS guest."""

import os
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from agentfs_bench.candidates import Candidate, DaemonViews, XfsOverlay, XfsReflinks

from .daemon import REAL_ROOT


def test_overlay_rejects_a_base_with_old_build_artifacts(tmp_path: Path) -> None:
    source = tmp_path / "base"
    (source / "target").mkdir(parents=True)
    (source / "target/binary").write_bytes(b"previous build")
    overlay = XfsOverlay(tmp_path, ["target"])
    try:
        with pytest.raises(ValueError, match="old build files"):
            overlay.load(source)
    finally:
        overlay.close()


@pytest.mark.skipif(not REAL_ROOT or "AGENTFS_VOLUME" not in os.environ, reason="needs the XFS VM")
@pytest.mark.parametrize("backend", [XfsReflinks, XfsOverlay, DaemonViews])
def test_xfs_comparison_checkpoint_and_branch(volume: Path, backend: type[Candidate]) -> None:
    if subprocess.check_output(["stat", "-fc", "%T", volume], text=True).strip() != "xfs":
        pytest.skip("needs the XFS VM")
    source = volume / "base"
    (source / "target").mkdir(parents=True)
    (source / "changed").write_bytes(b"old")
    (source / "removed").write_text("obsolete")
    made = backend(volume, ["target"])
    try:
        made.load(source)
        view = made.open("agent")
        (view / "removed").unlink()
        (view / "changed").write_bytes(b"new")
        (view / "target/library").write_text("warm")
        # Every caller on a shared view must receive a unique, restorable checkpoint.
        with ThreadPoolExecutor(4) as pool:
            saved = list(pool.map(made.checkpoint, ["agent"] * 4))
        assert len({item.path for item in saved}) == 4
        branch = made.branch("agent", "branch")
        (view / "changed").write_bytes(b"later")
        (view / "removed").write_text("came back")
        assert (branch / "target/library").read_text() == "warm"
        assert (branch / "changed").read_bytes() == b"new"
        assert not (branch / "removed").exists()
        for index, item in enumerate(saved):
            restored = made.restore(item, f"old{index}")
            assert (restored / "changed").read_bytes() == b"new"
            assert not (restored / "removed").exists()
            assert not (restored / "target/library").exists()
        assert (source / "changed").read_bytes() == b"old"
        assert (source / "removed").read_text() == "obsolete"
    finally:
        made.close()
