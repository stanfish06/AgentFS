"""Checks the claims the design rests on. Each runs against every layered candidate."""

import errno
import fcntl
import multiprocessing as mp
import os
import random
import shutil
import signal
import struct
import subprocess
import zlib
from ctypes import c_longlong
from multiprocessing.synchronize import Event
from pathlib import Path

import pytest

from agentfs_bench.candidates import Candidate

RECORD = struct.Struct("<QI")
WRITERS = 8

# What a candidate cannot do. Strict: the suite fails when a kernel changes one of these.
KNOWN_LIMITS = {
    ("test_restore_has_no_stale_build_folder", "overlay-trim"): (
        "deleting the build folder from the checkpoint uncovers the one in the layer below"
    ),
    ("test_different_files_have_different_identities", "overlay-trim"): (
        "layers in different subvolumes reuse inode numbers under one device number"
    ),
    ("test_different_files_have_different_identities", "overlay-split"): (
        "layers in different subvolumes reuse inode numbers under one device number"
    ),
    ("test_folder_from_the_start_can_be_renamed", "overlay-trim"): (
        "overlayfs refuses the rename without redirect_dir, which needs real root"
    ),
    ("test_folder_from_the_start_can_be_renamed", "overlay-split"): (
        "overlayfs refuses the rename without redirect_dir, which needs real root"
    ),
}


@pytest.fixture(autouse=True)
def mark_known_limits(request: pytest.FixtureRequest, candidate: Candidate) -> None:
    reason = KNOWN_LIMITS.get((request.node.originalname, candidate.name))
    if reason:
        request.node.add_marker(pytest.mark.xfail(reason=reason, strict=True))


def tree(root: Path, skip: tuple[str, ...] = ()) -> dict[str, bytes | None]:
    """Map every path below root to its content, None for folders."""
    found: dict[str, bytes | None] = {}
    for folder, names, files in os.walk(root):
        here = Path(folder)
        names[:] = [n for n in names if str((here / n).relative_to(root)) not in skip]
        found |= {str((here / n).relative_to(root)): None for n in names}
        found |= {str((here / n).relative_to(root)): (here / n).read_bytes() for n in files}
    return found


# --- isolation, branch and restore ---


def test_views_do_not_see_each_other(candidate: Candidate, source: Path) -> None:
    before = tree(source)
    a, b = candidate.open("a"), candidate.open("b")
    (a / "src/main.txt").write_text("changed by a")
    (b / "src/lib/util.txt").unlink()
    (b / "target/debug/app").write_text("built by b")
    assert (b / "src/main.txt").read_text() == "main\n" * 50
    assert (a / "src/lib/util.txt").exists()
    assert (a / "target/debug/app").read_text() == "built from version 1"
    assert tree(source) == before


def random_step(rng: random.Random, view: Path, plain: Path) -> None:
    """Make the same random change in a view and in a plain folder."""
    skip = ("node_modules", "target")
    entries = sorted(tree(plain, skip).items())
    files = [name for name, content in entries if content is not None]
    folders = [name for name, content in entries if content is None]
    fresh = f"new-{rng.randrange(10**9)}"
    action = rng.choice(["write", "append", "delete", "move", "mkdir", "rmtree", "move-folder"])
    target = rng.choice(files) if files else None
    folder = rng.choice(folders) if folders else None
    text = rng.randbytes(rng.randrange(1, 9000))
    for root in (view, plain):
        match action:
            case "write":
                (root / fresh).write_bytes(text)
            case "append" if target:
                with (root / target).open("ab") as handle:
                    handle.write(text)
            case "delete" if target:
                (root / target).unlink()
            case "move" if target:
                (root / target).rename(root / fresh)
            case "mkdir":
                (root / (folder or ".") / fresh).mkdir()
            case "rmtree" if folder:
                shutil.rmtree(root / folder)
            case "move-folder" if folder:
                # Falls back to copy and delete where the rename is refused, as mv does
                shutil.move(root / folder, root / fresh)


@pytest.mark.parametrize("seed", range(5))
def test_random_changes_survive_branch_and_restore(
    candidate: Candidate, volume: Path, source: Path, seed: int
) -> None:
    skip = ("node_modules", "target")
    rng = random.Random(seed)
    plain = volume / "plain"
    shutil.copytree(source, plain)
    view = candidate.open("v0")
    saved = []
    for generation in range(1, 5):
        for _ in range(25):
            random_step(rng, view, plain)
        assert tree(view, skip) == tree(plain, skip)
        saved.append((candidate.checkpoint(f"v{generation - 1}"), tree(plain, skip)))
        view = candidate.branch(f"v{generation - 1}", f"v{generation}")
        assert tree(view, skip) == tree(plain, skip)
    for number, (checkpoint, expected) in enumerate(saved):
        assert tree(candidate.restore(checkpoint, f"r{number}"), skip) == expected
    shutil.rmtree(plain)


def test_branch_keeps_build_output(candidate: Candidate) -> None:
    parent = candidate.open("lead")
    (parent / "target/debug/app").write_text("built by lead")
    assert (candidate.branch("lead", "child") / "target/debug/app").read_text() == "built by lead"


def test_restore_has_no_stale_build_folder(candidate: Candidate) -> None:
    view = candidate.open("a")
    (view / "lockfile").write_text("version 2")
    (view / "node_modules/pkg/index.js").write_text("version 2")
    restored = candidate.restore(candidate.checkpoint("a"), "b")
    assert (restored / "lockfile").read_text() == "version 2"
    package = restored / "node_modules/pkg/index.js"
    assert not package.exists() or package.read_text() == "version 2"


# --- checkpoints under writers ---


def write_records(folder: Path, done: c_longlong, stop: Event) -> None:
    """Append numbered records to file one, then file two, then publish the number."""
    with (
        (folder / "one").open("ab", buffering=0) as one,
        (folder / "two").open("ab", buffering=0) as two,
    ):
        number = 0
        while not stop.is_set():
            number += 1
            record = RECORD.pack(number, zlib.crc32(number.to_bytes(8)))
            one.write(record)
            two.write(record)
            done.value = number


def last_record(path: Path) -> int:
    data = path.read_bytes() if path.exists() else b""
    assert len(data) % RECORD.size == 0, f"{path} ends inside a record"
    for index, (number, crc) in enumerate(RECORD.iter_unpack(data), start=1):
        assert number == index and crc == zlib.crc32(number.to_bytes(8)), f"{path} is damaged"
    return len(data) // RECORD.size


def wait_until_stopped(process: mp.Process) -> None:
    stat = Path(f"/proc/{process.pid}/stat")
    while stat.read_text().rsplit(")", 1)[1].split()[0] != "T":
        pass


def test_paused_checkpoint_holds_every_finished_write(candidate: Candidate) -> None:
    """The writers are paused for the snapshot. Without that, btrfs flushes one file
    while another is written, and a checkpoint can miss writes that had returned."""
    view = candidate.open("a")
    stop = mp.Event()
    # Without a lock: a paused writer could hold it
    done = [mp.Value(c_longlong, 0, lock=False) for _ in range(WRITERS)]
    folders = [view / f"writer-{n}" for n in range(WRITERS)]
    for folder in folders:
        folder.mkdir()
    writers = [
        mp.Process(target=write_records, args=(folder, count, stop))
        for folder, count in zip(folders, done, strict=True)
    ]
    for writer in writers:
        writer.start()
    try:
        taken = []
        for _ in range(40):
            for writer in writers:
                os.kill(writer.pid or 0, signal.SIGSTOP)
            for writer in writers:
                wait_until_stopped(writer)
            finished = [count.value for count in done]
            taken.append((finished, candidate.checkpoint("a")))
            for writer in writers:
                os.kill(writer.pid or 0, signal.SIGCONT)
    finally:
        stop.set()
        for writer in writers:
            writer.join()
    for finished, checkpoint in taken:
        for number, minimum in enumerate(finished):
            saved = candidate.files(checkpoint) / f"writer-{number}"
            one, two = last_record(saved / "one"), last_record(saved / "two")
            assert two >= minimum, "a write finished before the checkpoint is missing"
            assert one >= two, "a later write is present without an earlier one"


# --- behaviour programs rely on ---


def test_different_files_have_different_identities(candidate: Candidate) -> None:
    """cp, tar and others take two paths with the same device and inode for one file."""
    view = candidate.open("a")
    for number in range(20):
        (view / f"new-{number}").write_text(str(number))
    seen: dict[tuple[int, int], str] = {}
    for name, content in tree(view).items():
        if content is not None:
            info = (view / name).stat()
            other = seen.setdefault((info.st_dev, info.st_ino), name)
            assert other == name, f"{name} and {other} look like the same file"


def test_folder_from_the_start_can_be_renamed(candidate: Candidate) -> None:
    view = candidate.open("a")
    try:
        (view / "data").rename(view / "renamed")
    except OSError as error:
        assert error.errno == errno.EXDEV
        pytest.fail("rename is refused with EXDEV")
    assert (view / "renamed/old/report.txt").read_text() == "report"


def add_lines(folder: Path, worker: int) -> None:
    for step in range(100):
        with (folder / "shared.log").open("a") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            handle.write(f"{worker} {step}\n")
        # Write then rename, as editors and caches do
        temporary = folder / f"state.{worker}"
        temporary.write_text(f"{worker} " * 500)
        temporary.replace(folder / "state")
        words = set((folder / "state").read_text().split())
        assert len(words) == 1, "a reader saw a half-written file"


def test_agents_share_one_view(candidate: Candidate) -> None:
    view = candidate.open("a")
    workers = [mp.Process(target=add_lines, args=(view, n)) for n in range(WRITERS)]
    for worker in workers:
        worker.start()
    for worker in workers:
        worker.join()
        assert worker.exitcode == 0
    lines = (view / "shared.log").read_text().splitlines()
    assert sorted(lines) == sorted(f"{w} {s}" for w in range(WRITERS) for s in range(100))


# --- list of changes ---


def test_send_lists_the_changes(candidate: Candidate) -> None:
    """btrfs names the paths that differ between two checkpoints, renames included."""
    if candidate.name != "snapshots":
        pytest.skip("overlays list their changes in the writable layer")
    if Path("/proc/self/uid_map").read_text().split() != ["0", "0", "4294967295"]:
        pytest.skip("btrfs send needs real root")
    view = candidate.open("a")
    before = candidate.checkpoint("a").path
    (view / "src/main.txt").write_text("changed")
    (view / "data/table.csv").unlink()
    (view / "data/old").rename(view / "archive")
    after = candidate.checkpoint("a").path
    dump = subprocess.run(
        f"btrfs send -q --no-data -p {before} {after} | btrfs receive --dump",
        shell=True,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.replace(f"./{after.name}/", "")
    changes = {
        (words[0], words[1], words[2].removeprefix("dest=") if words[0] == "rename" else "")
        for words in map(str.split, dump.splitlines())
        if words[0] not in ("snapshot", "utimes")
    }
    assert ("rename", "data/old", "archive") in changes
    assert ("unlink", "data/table.csv", "") in changes
    touched = {name for action, name, _ in changes if action not in ("rename", "unlink")}
    assert touched == {"src/main.txt"}
