"""Checks specific to file-granular XFS snapshots and protected checkpoint storage."""

import fcntl
import os
import signal
import stat
import struct
import subprocess
from collections.abc import Callable
from pathlib import Path

import pytest

from .daemon import AGENT, XFS, Daemon, Sandbox, refused
from .lists import entry, summary

if not XFS:
    pytest.skip("requires an XFS daemon store", allow_module_level=True)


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


def test_bind_mount_is_rejected_without_partial_checkpoint(daemon: Daemon, volume: Path) -> None:
    daemon.call("create")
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
