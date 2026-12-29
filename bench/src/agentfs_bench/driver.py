"""Calls bench-driver, the Zig program that makes the kernel calls."""

import subprocess
from pathlib import Path

DRIVER = Path(__file__).parents[3] / "zig-out/bin/bench-driver"


class DriverError(RuntimeError):
    pass


def _output(*args: str | Path) -> str:
    done = subprocess.run([DRIVER, *args], capture_output=True, text=True, check=False)
    if done.returncode != 0:
        raise DriverError(f"{' '.join(map(str, args))}: {done.stderr.strip()}")
    return done.stdout


def _run(*args: str | Path) -> float:
    """Run one operation and return the seconds the kernel call took."""
    return int(_output(*args)) / 1e9


def create(path: Path) -> float:
    return _run("create", path)


def snapshot(source: Path, dest: Path, *, writable: bool = False) -> float:
    return _run("snapshot", source, dest, "rw" if writable else "ro")


def reflink(source: Path, dest: Path, exclude: tuple[str, ...] = ()) -> float:
    """Time the XFS tree walk and durable publication inside bench-driver."""
    return _run("reflink", source, dest, *exclude)


def set_writable(path: Path, writable: bool) -> float:
    return _run("access", path, "rw" if writable else "ro")


def delete(path: Path) -> float:
    # The owner may delete a read-only snapshot only after making it writable
    return set_writable(path, True) + _run("delete", path)


def overlay(target: Path, upper: Path, work: Path, lowers: list[Path]) -> float:
    return _run("overlay", target, upper, work, *lowers)


def bind(source: Path, target: Path) -> float:
    return _run("bind", source, target)


def unmount(target: Path) -> float:
    return _run("unmount", target)


def small_files(count: int, size: int, folders: list[Path]) -> dict[str, float]:
    """Run the small file load, one thread per folder. Returns seconds per phase."""
    lines = _output("small-files", str(count), str(size), *folders).splitlines()
    return {phase: int(nanoseconds) / 1e9 for phase, nanoseconds in map(str.split, lines)}
