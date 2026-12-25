"""The mechanisms under comparison, behind one interface.

A candidate loads a source workspace once, then opens views of it. A view can be
branched, checkpointed and restored. Build folders are the paths whose content is
dropped from checkpoints because a build can recreate it.
"""

import shutil
import subprocess
import time
from abc import ABC, abstractmethod
from collections.abc import Sequence
from pathlib import Path
from typing import ClassVar

from pydantic import BaseModel

from agentfs_bench import driver


class Checkpoint(BaseModel):
    path: Path
    view: str
    # Seconds the agent waits
    seconds: float
    # Seconds of background work before the checkpoint is final
    background_seconds: float = 0.0


def clone_tree(source: Path, dest: Path) -> None:
    """Copy a tree file by file, sharing data blocks and keeping timestamps."""
    subprocess.run(["cp", "-aT", "--reflink=always", source, dest], check=True)


def slug(path: str) -> str:
    return path.replace("/", "+")


class Candidate(ABC):
    name: ClassVar[str]

    def __init__(self, volume: Path, build_dirs: Sequence[str] = ()) -> None:
        self.root = volume / f"candidate-{self.name}"
        self.build_dirs = tuple(build_dirs)
        self._mounts: list[Path] = []
        self._subvolumes: list[Path] = []
        self._count = 0
        for folder in ("layers", "views", "checkpoints", "mounts"):
            (self.root / folder).mkdir(parents=True)

    @abstractmethod
    def load(self, source: Path) -> None:
        """Take the source subvolume as the shared start of every view."""

    @abstractmethod
    def open(self, view: str) -> Path:
        """Open a view on the loaded workspace and return its work folder."""

    @abstractmethod
    def branch(self, parent: str, view: str) -> Path:
        """Open a view that starts from the current state of another one."""

    @abstractmethod
    def checkpoint(self, view: str) -> Checkpoint: ...

    @abstractmethod
    def restore(self, checkpoint: Checkpoint, view: str) -> Path:
        """Open a new view with the state of a checkpoint and empty build folders."""

    @abstractmethod
    def files(self, checkpoint: Checkpoint) -> Path:
        """Folder in which a checkpoint keeps the files written since the start."""

    def _checkpoint_path(self, view: str) -> Path:
        self._count += 1
        return self.root / "checkpoints" / f"{view}-{self._count}"

    def _snapshot(self, source: Path, dest: Path, *, writable: bool) -> float:
        seconds = driver.snapshot(source, dest, writable=writable)
        self._subvolumes.append(dest)
        return seconds

    def _create(self, path: Path) -> Path:
        driver.create(path)
        self._subvolumes.append(path)
        return path

    def _split_source(self, source: Path) -> tuple[Path, dict[str, Path]]:
        """Snapshot the source with its build folders moved to subvolumes of their own."""
        base = self.root / "layers/base"
        self._snapshot(source, base, writable=True)
        built: dict[str, Path] = {}
        for folder in self.build_dirs:
            built[folder] = self._create(self.root / "layers" / f"base.{slug(folder)}")
            inside = base / folder
            if inside.exists():
                clone_tree(inside, built[folder])
                shutil.rmtree(inside)
            inside.mkdir(parents=True)
            driver.set_writable(built[folder], False)
        driver.set_writable(base, False)
        return base, built

    def close(self) -> None:
        for mount in reversed(self._mounts):
            driver.unmount(mount)
        # Nested subvolumes were created after their parents, so delete them first
        for path in reversed(self._subvolumes):
            driver.delete(path)
        self._mounts.clear()
        self._subvolumes.clear()
        shutil.rmtree(self.root)


class PlainCopy(Candidate):
    """Every view and checkpoint is a copy of the whole folder that shares blocks."""

    name = "plain-copy"

    def load(self, source: Path) -> None:
        self._base = source

    def _view(self, view: str) -> Path:
        return self.root / "views" / view

    def open(self, view: str) -> Path:
        clone_tree(self._base, self._view(view))
        return self._view(view)

    def branch(self, parent: str, view: str) -> Path:
        clone_tree(self._view(parent), self._view(view))
        return self._view(view)

    def checkpoint(self, view: str) -> Checkpoint:
        path = self._checkpoint_path(view)
        start = time.perf_counter()
        clone_tree(self._view(view), path)
        seconds = time.perf_counter() - start
        start = time.perf_counter()
        for folder in self.build_dirs:
            shutil.rmtree(path / folder, ignore_errors=True)
        background = time.perf_counter() - start
        return Checkpoint(path=path, view=view, seconds=seconds, background_seconds=background)

    def restore(self, checkpoint: Checkpoint, view: str) -> Path:
        clone_tree(checkpoint.path, self._view(view))
        return self._view(view)

    def files(self, checkpoint: Checkpoint) -> Path:
        return checkpoint.path


class OverlayTrim(Candidate):
    """Overlay per view on one writable subvolume. A checkpoint is a snapshot of it,
    from which the build folders are then deleted."""

    name = "overlay-trim"

    def load(self, source: Path) -> None:
        base = self.root / "layers/base"
        self._snapshot(source, base, writable=False)
        self._lowers: dict[str, list[Path]] = {"": [base]}

    def _writable(self, view: str) -> Path:
        return self.root / "views" / view

    def _mount(self, view: str, lowers: list[Path]) -> Path:
        writable = self._writable(view)
        (writable / "up").mkdir(exist_ok=True)
        (writable / "work").mkdir(exist_ok=True)
        target = self.root / "mounts" / view
        target.mkdir()
        driver.overlay(target, writable / "up", writable / "work", lowers)
        self._mounts.append(target)
        self._lowers[view] = lowers
        return target

    def open(self, view: str) -> Path:
        self._create(self._writable(view))
        return self._mount(view, self._lowers[""])

    def branch(self, parent: str, view: str) -> Path:
        layer = self.root / "layers" / view
        self._snapshot(self._writable(parent), layer, writable=False)
        self._create(self._writable(view))
        return self._mount(view, [layer / "up", *self._lowers[parent]])

    def checkpoint(self, view: str) -> Checkpoint:
        path = self._checkpoint_path(view)
        seconds = self._snapshot(self._writable(view), path, writable=True)
        start = time.perf_counter()
        for folder in (*(f"up/{name}" for name in self.build_dirs), "work"):
            shutil.rmtree(path / folder, ignore_errors=True)
        driver.set_writable(path, False)
        background = time.perf_counter() - start
        return Checkpoint(path=path, view=view, seconds=seconds, background_seconds=background)

    def restore(self, checkpoint: Checkpoint, view: str) -> Path:
        self._snapshot(checkpoint.path, self._writable(view), writable=True)
        return self._mount(view, self._lowers[checkpoint.view])

    def files(self, checkpoint: Checkpoint) -> Path:
        return checkpoint.path / "up"


class OverlaySplit(OverlayTrim):
    """As OverlayTrim, but each build folder is an overlay of its own, mounted at its
    path. A checkpoint never contains it, so nothing is deleted afterwards."""

    name = "overlay-split"

    def load(self, source: Path) -> None:
        base, built = self._split_source(source)
        self._lowers = {"": [base]}
        self._build_lowers = {"": {folder: [path] for folder, path in built.items()}}
        self._empty = self._create(self.root / "layers/empty")

    def _build(self, view: str, folder: str) -> Path:
        return self.root / "views" / f"{view}.{slug(folder)}"

    def _mount_build(self, view: str, lowers: dict[str, list[Path]]) -> None:
        for folder, layers in lowers.items():
            writable = self._create(self._build(view, folder))
            (writable / "up").mkdir()
            (writable / "work").mkdir()
            target = self.root / "mounts" / view / folder
            target.mkdir(parents=True, exist_ok=True)
            driver.overlay(target, writable / "up", writable / "work", layers)
            self._mounts.append(target)
        self._build_lowers[view] = lowers

    def open(self, view: str) -> Path:
        target = super().open(view)
        self._mount_build(view, self._build_lowers[""])
        return target

    def branch(self, parent: str, view: str) -> Path:
        target = super().branch(parent, view)
        lowers: dict[str, list[Path]] = {}
        for folder, below in self._build_lowers[parent].items():
            layer = self.root / "layers" / f"{view}.{slug(folder)}"
            self._snapshot(self._build(parent, folder), layer, writable=False)
            lowers[folder] = [layer / "up", *below]
        self._mount_build(view, lowers)
        return target

    def checkpoint(self, view: str) -> Checkpoint:
        path = self._checkpoint_path(view)
        seconds = self._snapshot(self._writable(view), path, writable=False)
        return Checkpoint(path=path, view=view, seconds=seconds)

    def restore(self, checkpoint: Checkpoint, view: str) -> Path:
        target = super().restore(checkpoint, view)
        self._mount_build(view, {folder: [self._empty] for folder in self.build_dirs})
        return target


class Snapshots(Candidate):
    """Every view is a writable snapshot. Build folders are nested subvolumes, which
    btrfs leaves out of a snapshot."""

    name = "snapshots"

    def load(self, source: Path) -> None:
        self._base, self._built = self._split_source(source)

    def _view(self, view: str) -> Path:
        return self.root / "views" / view

    def _add_build(self, view: str, sources: dict[str, Path | None]) -> None:
        for folder, source in sources.items():
            inside = self._view(view) / folder
            # The snapshot has an empty folder where the nested subvolume was
            if inside.exists():
                inside.rmdir()
            if source is None:
                self._create(inside)
            else:
                self._snapshot(source, inside, writable=True)

    def open(self, view: str) -> Path:
        self._snapshot(self._base, self._view(view), writable=True)
        self._add_build(view, dict(self._built))
        return self._view(view)

    def branch(self, parent: str, view: str) -> Path:
        self._snapshot(self._view(parent), self._view(view), writable=True)
        self._add_build(view, {name: self._view(parent) / name for name in self.build_dirs})
        return self._view(view)

    def checkpoint(self, view: str) -> Checkpoint:
        path = self._checkpoint_path(view)
        seconds = self._snapshot(self._view(view), path, writable=False)
        return Checkpoint(path=path, view=view, seconds=seconds)

    def restore(self, checkpoint: Checkpoint, view: str) -> Path:
        self._snapshot(checkpoint.path, self._view(view), writable=True)
        self._add_build(view, dict.fromkeys(self.build_dirs))
        return self._view(view)

    def files(self, checkpoint: Checkpoint) -> Path:
        return checkpoint.path


CANDIDATES: dict[str, type[Candidate]] = {
    cls.name: cls for cls in (PlainCopy, OverlayTrim, OverlaySplit, Snapshots)
}
