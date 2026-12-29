"""Only comparable builds that picked up the current agent's edit may enter the report."""

import json
from pathlib import Path

import pytest

from agentfs_bench.candidates import DaemonViews, PlainDirectory
from agentfs_bench.compare_builds import Batch, edit, report, trials, verify
from agentfs_bench.sources import PROJECTS


def test_order_and_pairing(tmp_path: Path) -> None:
    for store in ("btrfs", "xfs"):
        a, b, c, d = trials("web", store, [8], 2)
        assert a.backend == d.backend and b.backend == c.backend
        assert {a.backend, b.backend} == {PlainDirectory.name, DaemonViews.name}
        batch = Batch(**a.model_dump(), step=1, seconds=[2.0] * 8, wall_seconds=2.0)
        with pytest.raises(RuntimeError, match="unpaired"):
            report(tmp_path, [batch])


def test_web_rejects_an_old_chunk(tmp_path: Path) -> None:
    project = PROJECTS["web"]
    (tmp_path / project.edit).parent.mkdir()
    marker = edit(project, tmp_path, "", 1, 2)
    dist = tmp_path / "dist"
    assets = dist / "assets"
    assets.mkdir(parents=True)
    (assets / "old.js").write_text(marker)
    (assets / "new.js").write_text("previous version")
    (dist / "index.html").write_text('<script src="/assets/new.js"></script>')
    with pytest.raises(RuntimeError, match="missing"):
        verify(project, tmp_path, marker, measured=True)
    (assets / "new.js").write_text(marker)
    verify(project, tmp_path, marker, measured=True)


@pytest.mark.parametrize("artifacts", [[("rg", True)], [("dependency", False), ("rg", False)]])
def test_cargo_rejects_skipped_edit_or_cold_dependency(
    tmp_path: Path, artifacts: list[tuple[str, bool]]
) -> None:
    target = tmp_path / "target"
    target.mkdir()
    (target / "agentfs-build.json").write_text(
        "\n".join(
            json.dumps({"reason": "compiler-artifact", "target": {"name": name}, "fresh": fresh})
            for name, fresh in artifacts
        )
    )
    with pytest.raises(RuntimeError, match="rebuild"):
        verify(PROJECTS["rust"], tmp_path, "marker", measured=True)
