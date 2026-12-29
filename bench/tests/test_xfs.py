"""Checks specific to file-granular XFS snapshots and protected checkpoint storage."""

import ctypes
import errno
import fcntl
import os
import select
import signal
import stat
import struct
import subprocess
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from .daemon import AGENT, XFS, Daemon, Disk, Sandbox, refused
from .lists import entry, summary
from .repositories import commit, git, start
from .work import IMMUTABLE, set_flag

if not XFS:
    pytest.skip("requires an XFS daemon store", allow_module_level=True)


def test_git_unlock_during_clone(daemon: Daemon) -> None:
    """Release a short-lived Git lock between enumeration and metadata copy."""
    child = start(daemon)
    head = commit(daemon.view(), "parent", {"new": "committed"})
    daemon.call("checkpoint", view="main")
    lock = child / ".git/index.lock"
    lock.touch()
    note = child / "notes"
    note.write_text("before")

    # FAN_OPEN_PERM stops the clone on this inode, without a timing-dependent sleep.
    libc = ctypes.CDLL(None, use_errno=True)
    permission = 0x10000
    fan = libc.fanotify_init(0x05, os.O_RDONLY | os.O_CLOEXEC)  # CLOEXEC | CLASS_CONTENT
    assert fan >= 0, os.strerror(ctypes.get_errno())
    with ThreadPoolExecutor(max_workers=1) as pool:
        try:
            mask = ctypes.c_uint64(permission)
            rc = libc.fanotify_mark(fan, 1, mask, -100, os.fsencode(lock))  # MARK_ADD
            assert rc == 0, os.strerror(ctypes.get_errno())
            request = pool.submit(daemon.call, "rebase", view="child")
            assert select.select([fan], [], [], 10)[0], "clone did not open the lock"
            event = struct.Struct("=IBBHQii")
            _, version, _, _, kind, fd, _ = event.unpack(os.read(fan, event.size))
            try:
                assert version == 3 and kind == permission
                assert os.path.samestat(lock.stat(), os.fstat(fd))
                # The walk already copied top-level files. A fresh walk must see this edit.
                note.write_text("after")
                lock.unlink()
                os.write(fan, struct.pack("=iI", fd, 1))  # FAN_ALLOW
            finally:
                os.close(fd)
        finally:
            os.close(fan)
        request.result(timeout=10)

    assert git(child, "rev-parse", "HEAD") == head
    assert (daemon.saved("child@1") / "notes").read_text() == "after"
    assert not (daemon.saved("child@1") / ".git/index.lock").exists()
    assert not any(daemon.saved("child@1").parent.glob(".copy-*"))


def shared_extent(path: Path) -> bool:
    """FIEMAP_EXTENT_SHARED distinguishes a reflink from a byte-for-byte copy."""
    fiemap = struct.Struct("=QQIIII")
    extent = struct.Struct("=QQQQQIIII")
    buffer = bytearray(fiemap.size + extent.size)
    fiemap.pack_into(buffer, 0, 0, 2**64 - 1, 1, 0, 1, 0)  # FIEMAP_FLAG_SYNC, one extent
    with path.open("rb") as file:
        fcntl.ioctl(file, 0xC020660B, buffer)  # FS_IOC_FIEMAP
    assert fiemap.unpack_from(buffer)[3] == 1
    return bool(extent.unpack_from(buffer, fiemap.size)[5] & 0x2000)


def test_clone_preserves_entries_and_shares_data(daemon: Daemon) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT)
    main = daemon.view()
    (main / "dir").mkdir()
    file = main / "dir/a"
    file.write_bytes(b"x" * 65536)
    os.chown(file, AGENT, AGENT)
    file.chmod(0o6750)
    os.setxattr(file, "user.comment", b"initial")
    (main / "alias").hardlink_to(file)
    (main / "link").symlink_to("/outside")
    os.mkfifo(main / "pipe")
    timestamp = 1_627_342_571_123_456_789
    os.utime(file, ns=(timestamp, timestamp))

    child = daemon.branch("child")
    saved = daemon.saved("main@1")
    for tree in (child, saved):
        copy = tree / "dir/a"
        assert shared_extent(copy)
        assert not copy.samefile(file) and copy.samefile(tree / "alias")
        assert copy.stat().st_uid == copy.stat().st_gid == AGENT
        assert stat.S_IMODE(copy.stat().st_mode) == 0o6750
        assert copy.stat().st_mtime_ns == timestamp
        assert os.getxattr(copy, "user.comment") == b"initial"
        assert (tree / "link").readlink() == Path("/outside")
        assert stat.S_ISFIFO((tree / "pipe").stat().st_mode)
    (child / "alias").write_text("child")
    file.write_text("main")
    assert (saved / "dir/a").read_bytes() == b"x" * 65536
    assert (child / "dir/a").read_text() == "child"
    assert (main / "alias").read_text() == "main"


def test_rename_and_edit_after_restore(daemon: Daemon) -> None:
    daemon.call("create")
    main = daemon.view()
    (main / "a").write_text("before")
    (main / "b").hardlink_to(main / "a")
    (main / "docs").mkdir()
    (main / "docs/file").write_text("notes")
    daemon.call("checkpoint", view="main")
    daemon.call("restore", checkpoint="main@1", view="restored")
    restored = daemon.view("restored")
    (restored / "docs").rename(restored / "notes")
    (restored / "a").rename(restored / "c")
    timestamp = (restored / "b").stat().st_mtime_ns
    (restored / "b").write_text("edited")
    os.utime(restored / "b", ns=(timestamp, timestamp))
    daemon.call("checkpoint", view="restored")
    assert summary(daemon, "restored@1") == {
        "notes": "moved from docs",
        "c": "moved from a",
        "b": "changed",
    }
    assert {item["path"] for item in entry(daemon, "restored@1")[1] if item["content"]} == {
        "b",
        "c",
    }
    daemon.stop(signal.SIGKILL)
    daemon.start()
    (restored / "c").rename(restored / "again")
    daemon.call("checkpoint", view="restored")
    assert summary(daemon, "restored@2") == {"again": "moved from c"}
    assert (daemon.saved("restored@2") / "again").read_text() == "edited"
    assert (daemon.saved("main@1") / "a").read_text() == "before"


def test_build_folder_moved_into_source_is_kept(daemon: Daemon) -> None:
    daemon.call("create", build=["target"])
    main = daemon.view()
    (main / "target/binary").write_bytes(b"built")
    (main / "target").rename(main / "kept")
    (main / "target").mkdir()
    (main / "target/new").write_text("branch only")
    child = daemon.branch("child")
    saved = daemon.saved("main@1")
    assert (saved / "kept/binary").read_bytes() == b"built"
    assert not (saved / "target").exists()
    assert (child / "target/new").read_text() == "branch only"
    daemon.call("restore", checkpoint="main@1", view="old")
    assert list((daemon.view("old") / "target").iterdir()) == []


def test_branch_keeps_links_across_build_boundaries(daemon: Daemon) -> None:
    daemon.call("create", build=["target", "dist"])
    main = daemon.view()
    (main / "source").write_text("base")
    for path in ("target/link", "dist/link"):
        (main / path).hardlink_to(main / "source")
    child = daemon.branch("child")
    saved = daemon.saved("main@1")
    assert not (saved / "target").exists() and not (saved / "dist").exists()
    assert (child / "target/link").samefile(child / "source")
    assert (child / "dist/link").samefile(child / "source")
    (child / "target/link").write_text("changed")
    assert (child / "source").read_text() == "changed"
    assert (main / "source").read_text() == (saved / "source").read_text() == "base"
    daemon.call("checkpoint", view="child")
    assert summary(daemon, "child@1") == {"source": "changed"}


def test_checkpoint_is_private_to_daemon(daemon: Daemon, sandbox: Callable[[str], Sandbox]) -> None:
    daemon.call("create", uid=AGENT, gid=AGENT)
    file = daemon.view() / "file"
    file.write_text("before")
    os.chown(file, AGENT, AGENT)
    daemon.call("checkpoint", view="main")
    saved = daemon.saved("main@1") / "file"
    agent = sandbox("writer")
    command = ["sh", "-ec", 'echo ok > file; echo bad > "$1"', "sh", saved]
    assert agent.run(command, daemon.view()).wait(timeout=5) != 0
    assert file.read_text() == "ok\n" and saved.read_text() == "before"


@pytest.mark.parametrize("build", [[], ["outside/dist"]])
def test_bind_mount_is_rejected_without_partial_checkpoint(
    daemon: Daemon, volume: Path, build: list[str]
) -> None:
    daemon.call("create", build=build)
    (daemon.view() / "a").write_bytes(b"other file")
    mount = daemon.view() / "outside"
    mount.mkdir()
    outside = volume / "other"
    outside.mkdir()
    (outside / "file").write_text("private")
    subprocess.run(["mount", "--bind", outside, mount], check=True)
    try:
        assert refused(lambda: daemon.call("checkpoint", view="main")) == "CrossDevice"
    finally:
        subprocess.run(["umount", mount], check=True)
    assert (outside / "file").read_text() == "private"
    assert not (outside / "dist").exists()
    assert daemon.call("checkpoints", view="main") == []
    assert not daemon.leftovers()


def test_unpublished_trees_are_collected_after_crash(daemon: Daemon) -> None:
    daemon.call("create")
    daemon.call("checkpoint", view="main")
    daemon.stop(signal.SIGKILL)
    for parent in (daemon.view().parent, daemon.saved("main@1").parent):
        (parent / ".copy-123").mkdir()
        (parent / ".copy-123/incomplete").touch()
    daemon.start()
    assert [row["checkpoint"] for row in daemon.call("checkpoints", view="main")] == ["main@1"]
    assert daemon.view().is_dir() and daemon.saved("main@1").is_dir()
    assert not daemon.leftovers()


def test_reflink_disabled_is_rejected(volume: Path) -> None:
    image = volume / "no-reflink.img"
    with image.open("wb") as file:
        file.truncate(512 << 20)
    subprocess.run(["mkfs.xfs", "-q", "-m", "reflink=0", image], check=True)
    mounted = volume / "mounted"
    mounted.mkdir()
    subprocess.run(["mount", "-t", "xfs", "-o", "loop", image, mounted], check=True)
    try:
        daemon = Daemon(mounted)
        try:
            with pytest.raises(RuntimeError, match=r"Unsupported|reflink"):
                daemon.start()
        finally:
            daemon.stop()
    finally:
        subprocess.run(["umount", mounted], check=True)


def test_full_volume_can_reopen_to_free_space(disk: Disk) -> None:
    daemon = disk.daemon
    daemon.start()
    daemon.call("create")
    data = daemon.view() / "large"
    data.write_bytes(b"x" * (16 << 20))
    daemon.call("checkpoint", view="main")
    data.unlink()
    daemon.call("checkpoint", view="main")
    daemon.call("log", view="main")
    daemon.stop()
    with (disk.mounted / "filler").open("wb") as filler:
        offset = 0
        for size in (32 << 20, 1 << 20, 64 << 10, 4096):
            with pytest.raises(OSError) as full:
                while True:
                    os.posix_fallocate(filler.fileno(), offset, size)
                    offset += size
            assert full.value.errno == errno.ENOSPC
        os.fsync(filler.fileno())
    daemon.start()
    daemon.call("forget", checkpoint="main@1")
    assert not daemon.saved("main@1").exists()
    data.write_bytes(b"y" * (4 << 20))
    assert daemon.call("checkpoint", view="main")["checkpoint"] == "main@3"


def test_discard_removes_immutable_links_inside_retired_view(daemon: Daemon) -> None:
    daemon.call("create")
    file = daemon.view() / "a"
    file.write_text("saved")
    (daemon.view() / "alias").hardlink_to(file)
    set_flag(file, IMMUTABLE)
    saved = daemon.saved(daemon.call("discard", view="main")["checkpoint"])
    assert (saved / "a").read_text() == "saved" and (saved / "a").samefile(saved / "alias")
    assert not daemon.leftovers()


def test_retirement_keeps_immutable_flag_on_external_links(daemon: Daemon, volume: Path) -> None:
    daemon.call("create")
    outside = volume / "other"
    outside.write_text("protected")
    (daemon.view() / "alias").hardlink_to(outside)
    set_flag(outside, IMMUTABLE)
    try:
        daemon.call("discard", view="main")
        assert daemon.call("views") == []
        assert daemon.leftovers()
        with pytest.raises(PermissionError):
            outside.write_text("forbidden")
    finally:
        set_flag(outside, 0)
    # An administrator has released the shared inode. Recovery can now finish.
    daemon.stop()
    assert "cannot delete .old-" in daemon.log.read_text()
    daemon.log.write_text("")
    daemon.start()
    assert outside.read_text() == "protected" and not daemon.leftovers()
