"""Exercise a private view with raw Linux FUSE requests and independent mounts."""

import concurrent.futures
import contextlib
import errno
import fcntl
import mmap
import os
import resource
import selectors
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

TOOL = Path(sys.argv[1]).resolve()
RESULTS = Path(__file__).resolve().parents[1] / "bench" / "results"
TIMEOUT = 5
REQUEST = struct.Struct("<IIQQIIII")
REPLY = struct.Struct("<IiQ")
INIT = struct.pack("<IIII", 7, 38, 128 * 1024, (1 << 1) | (1 << 10))


class Connection:
    """A kernel-independent client for invalid, fragmented and stale requests."""

    def __init__(self, path: Path):
        self.peer = socket.socket(socket.AF_UNIX)
        self.peer.settimeout(TIMEOUT)
        self.peer.connect(str(path))
        self.seq = 0

    def frame(self, op: int, node: int, data: bytes) -> bytes:
        self.seq += 1
        return (
            REQUEST.pack(REQUEST.size + len(data), op, self.seq, node, 0, 0, 1, 0)
            + data
        )

    def receive(self, size: int) -> bytes:
        buf = bytearray()
        while len(buf) < size:
            chunk = self.peer.recv(size - len(buf))
            if not chunk:
                raise EOFError("unexpected end of FUSE response")
            buf.extend(chunk)
        return bytes(buf)

    def exchange(self, op: int, node: int, data: bytes) -> tuple[int, bytes]:
        frame = self.frame(op, node, data)
        self.peer.sendall(frame[:7])
        self.peer.sendall(frame[7:])
        length, status, unique = REPLY.unpack(self.receive(REPLY.size))
        if unique != self.seq or not REPLY.size <= length <= 140000:
            raise AssertionError((op, unique, status, length))
        return -status, self.receive(length - REPLY.size)

    def call(self, op: int, node: int, data: bytes = b"", error: int = 0) -> bytes:
        status, reply = self.exchange(op, node, data)
        if status != error:
            raise AssertionError((op, self.seq, status, error))
        return reply

    def lookup(self, name: bytes) -> int:
        return struct.unpack_from("<Q", self.call(1, 1, name + b"\0"))[0]

    def opened(self, node: int) -> int:
        return struct.unpack_from("<Q", self.call(14, node, struct.pack("<II", 0, 0)))[
            0
        ]


class View(unittest.TestCase):
    def setUp(self):
        RESULTS.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix="viewfs-", dir=RESULTS)
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root = self.base / "root"
        self.root.mkdir()
        if os.geteuid() == 0:
            os.chown(self.root, 1000, 1000)
        # Unix socket names must fit sun_path even in deeply nested checkouts.
        sockets = tempfile.TemporaryDirectory(prefix="viewfs-")
        self.addCleanup(sockets.cleanup)
        self.sock = Path(sockets.name) / "local"
        self.extra = Path(sockets.name) / "guest_4520"
        self.server = self.launch(
            "serve", self.root, "unix:" + str(self.sock), "unix:" + str(self.extra)
        )
        assert self.server.stderr is not None
        with selectors.DefaultSelector() as ready:
            ready.register(self.server.stderr, selectors.EVENT_READ)
            self.assertTrue(ready.select(TIMEOUT))
        self.assertEqual(self.server.stderr.readline(), b"viewfs: ready\n")
        self.assertEqual(stat.S_IMODE(self.sock.stat().st_mode), 0o600)

    def launch(self, *args: str | Path) -> subprocess.Popen:
        process = subprocess.Popen([TOOL, *args], stderr=subprocess.PIPE)
        assert process.stderr is not None
        self.addCleanup(process.stderr.close)
        self.addCleanup(self.stop, process)
        return process

    def stop(self, process: subprocess.Popen):
        if process.poll() is not None:
            return
        process.terminate()
        try:
            code = process.wait(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
            raise
        assert process.stderr is not None
        self.assertEqual(code, 0, process.stderr.read().decode())


class Protocol(View):
    def connect(self, init: bool = True) -> Connection:
        client = Connection(self.sock)
        self.addCleanup(client.peer.close)
        if init:
            client.call(26, 0, INIT)
        return client

    def test_single_components_and_pinned_symlinks(self):
        outside = self.base / "outside"
        outside.write_bytes(b"original")
        (self.root / "link").symlink_to(outside)
        client = self.connect()
        for name in (b"", b"x", b".\0", b"..\0", b"../outside\0", b"/foo\0", b"x\0y\0"):
            client.call(1, 1, name, errno.EINVAL)
        node = client.lookup(b"link")
        self.assertEqual(client.call(5, node), bytes(outside))
        client.call(
            14, node, struct.pack("<II", os.O_TRUNC | os.O_WRONLY, 0), errno.ELOOP
        )
        self.assertEqual(outside.read_bytes(), b"original")
        client.call(35, 1, b"", errno.EINVAL)
        client.call(42, 0, struct.pack("<II", 100, 0), errno.EINVAL)
        client.call(12, 1, struct.pack("<Q", 1) + b"link\0../outside\0", errno.EINVAL)

    def test_reconnect_and_reuse(self):
        (self.root / "f").write_bytes(b"data")
        client = self.connect()
        old_node = client.lookup(b"f")
        old = client.opened(old_node)
        client.call(18, old_node, struct.pack("<QIIQ", old, 0, 0, 0))
        client.peer.sendall(client.frame(2, old_node, struct.pack("<Q", 1)))
        client.call(3, old_node, error=errno.ESTALE)
        for session in (client, self.connect()):
            node = session.lookup(b"f")
            current = session.opened(node)
            self.assertNotEqual(node, old_node)
            self.assertNotEqual(current, old)
            read = struct.pack("<QQIIQII", old, 0, 4, 0, 0, 0, 0)
            session.call(15, node, read, errno.EBADF)
            valid = struct.pack("<QQIIQII", current, 0, 4, 0, 0, 0, 0)
            self.assertEqual(session.call(15, node, valid), b"data")
            session.call(16, node, valid + b"abc", errno.EINVAL)

    def test_bad_lengths_only_close_one_connection(self):
        keeper = self.connect()
        for length in (0, 39, 2**32 - 1):
            client = self.connect(False)
            client.peer.sendall(REQUEST.pack(length, 26, 1, 0, 0, 0, 0, 0))
            self.assertEqual(client.peer.recv(1), b"")
        keeper.call(3, 1)
        keeper.call(26, 0, INIT, errno.EPROTO)

    def test_listener_never_replaces_an_existing_path(self):
        other = self.sock.with_name("busy")
        other.write_bytes(b"owned")
        result = subprocess.run(
            [TOOL, "serve", self.root, f"unix:{other}"],
            check=False,
            stderr=subprocess.PIPE,
            timeout=TIMEOUT,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(other.read_bytes(), b"owned")

    def test_descriptor_pressure_has_no_side_effects(self):
        file = self.root / "existing"
        file.write_bytes(b"original")
        file.chmod(0o666)
        create = struct.pack("<IIII", os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o644, 0, 0)
        for low_limit in (False, True):
            if low_limit:
                # Only future workers of this disposable server inherit this limit.
                _, hard = resource.prlimit(self.server.pid, resource.RLIMIT_NOFILE)
                resource.prlimit(self.server.pid, resource.RLIMIT_NOFILE, (32, hard))
            client = self.connect()
            node = client.lookup(b"existing")
            opened = []
            for _ in range(10000):
                status, reply = client.exchange(14, node, struct.pack("<II", 0, 0))
                if status == errno.EMFILE:
                    break
                self.assertEqual(status, 0)
                opened.append(struct.unpack_from("<Q", reply)[0])
            else:
                self.fail("no handle limit")
            self.assertGreaterEqual(len(opened), 2)
            client.call(
                14, node, struct.pack("<II", os.O_TRUNC | os.O_WRONLY, 0), errno.EMFILE
            )
            self.assertEqual(file.read_bytes(), b"original")
            if low_limit:
                client.call(9, 1, struct.pack("<II", 0o755, 0) + b"dir\0", errno.EMFILE)
                self.assertFalse((self.root / "dir").exists())
                # One descriptor can create a file, but pinning it needs another.
                client.call(18, node, struct.pack("<QIIQ", opened.pop(), 0, 0, 0))
            client.call(35, 1, create + b"lock\0", errno.EMFILE)
            self.assertFalse((self.root / "lock").exists())
            for _ in range(2):
                client.call(18, node, struct.pack("<QIIQ", opened.pop(), 0, 0, 0))
            client.call(35, 1, create + b"lock\0")
            self.assertTrue((self.root / "lock").exists())
            (self.root / "lock").unlink()
            client.peer.close()

    def test_disconnect_while_waiting_for_a_native_lock(self):
        _, hard = resource.prlimit(self.server.pid, resource.RLIMIT_NOFILE)
        resource.prlimit(self.server.pid, resource.RLIMIT_NOFILE, (32, hard))
        client = self.connect()
        with (self.root / "lock").open("w+b") as host:
            os.fchmod(host.fileno(), 0o666)
            node = client.lookup(b"lock")
            reply = client.call(14, node, struct.pack("<II", os.O_RDWR, 0))
            handle = struct.unpack_from("<Q", reply)[0]

            def lock(owner: int, flags: int = 0) -> bytes:
                return struct.pack(
                    "<QQQQIIII", handle, owner, 0, 2**63 - 1, fcntl.F_WRLCK, 0, flags, 0
                )

            fcntl.lockf(host, fcntl.LOCK_EX)
            # A failed nonblocking request must not retain a descriptor per owner.
            for owner in range(100):
                client.call(32, node, lock(owner), errno.EAGAIN)
            client.call(32, node, lock(100, 1))  # FUSE_LK_FLOCK is independent.
            with self.assertRaises(BlockingIOError):
                fcntl.flock(host, fcntl.LOCK_EX | fcntl.LOCK_NB)
            client.peer.sendall(client.frame(33, node, lock(101)))  # FUSE_SETLKW
            client.call(3, node)  # The worker can still process requests.
            client.peer.close()
            until = time.monotonic() + TIMEOUT
            while True:
                try:
                    fcntl.flock(host, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= until:
                        self.fail("disconnected waiter still holds the flock")
                    time.sleep(0.01)

    def test_guest_cannot_assign_host_root_ownership(self):
        client = self.connect()
        before = self.root.stat()
        # FUSE_SETATTR with FATTR_UID | FATTR_GID.
        client.call(4, 1, struct.pack("<I", 6) + bytes(84), errno.EPERM)
        after = self.root.stat()
        self.assertEqual((before.st_uid, before.st_gid), (after.st_uid, after.st_gid))


class Mounted(View):
    def mount(self, name: str, endpoint: Path) -> tuple[Path, subprocess.Popen]:
        path = self.base / name
        path.mkdir()
        process = self.launch("mount", path, "unix:" + str(endpoint))
        until = time.monotonic() + TIMEOUT
        while not path.is_mount():
            if process.poll() is not None:
                assert process.stderr is not None
                self.fail(process.stderr.read().decode())
            if time.monotonic() > until:
                self.fail(f"mount timeout at {path}")
            time.sleep(0.01)
        return path, process

    def setUp(self):
        super().setUp()
        self.a, self.first = self.mount("a", self.sock)
        self.b, self.second = self.mount("b", self.extra)
        self.c, self.third = self.mount("c", self.extra)

    def test_reopen_rename_links_and_mmap(self):
        a, b, c = self.a / "file", self.b / "file", self.c / "file"
        a.write_bytes(b"abc")
        self.assertEqual(b.read_bytes(), b"abc")
        c.write_bytes(b"xyz")
        self.assertEqual(b.read_bytes(), b"xyz")
        with b.open("rb") as old:
            other = self.c / "changed"
            other.write_bytes(b"new")
            other.replace(c)
            self.assertEqual(a.read_bytes(), b"new")
            self.assertEqual(old.read(), b"xyz")
        (self.a / "copy").hardlink_to(a)
        (self.b / "link").symlink_to("copy")
        self.assertTrue((self.c / "link").samefile(c))
        with c.open("r+b") as f, mmap.mmap(f.fileno(), 3) as pages:
            pages[0] = ord("N")
            pages.flush()
        self.assertEqual((self.b / "copy").read_bytes(), b"New")
        a.chmod(0o755)
        self.assertEqual(stat.S_IMODE(c.stat().st_mode), 0o755)
        os.setxattr(a, "user.test", b"\0x")
        self.assertEqual(os.getxattr(c, "user.test"), b"\0x")
        self.assertIn("user.test", os.listxattr(b))
        os.removexattr(c, "user.test")
        self.assertNotIn("user.test", os.listxattr(a))

    def test_inode_numbers_survive_reopen_and_remount(self):
        (self.a / "file").write_bytes(b"contents")
        (self.c / "copy").hardlink_to(self.c / "file")
        ino = (self.root / "file").stat().st_ino
        for mount in (self.a, self.b, self.c):
            with os.scandir(mount) as listing:
                entries = {item.name: item.inode() for item in listing}
            self.assertEqual(entries, {"file": ino, "copy": ino})
            self.assertEqual((mount / "file").stat().st_ino, ino)
            self.assertEqual((mount / "copy").stat().st_ino, ino)
        self.stop(self.first)
        (self.b / "file").rename(self.b / "renamed")
        fresh, _ = self.mount("fresh", self.sock)
        self.assertEqual((fresh / "renamed").stat().st_ino, ino)
        replacement = self.root / "new"
        replacement.write_bytes(b"replacement")
        replacement.replace(self.root / "renamed")
        self.assertNotEqual((fresh / "renamed").stat().st_ino, ino)
        self.assertEqual((fresh / "copy").stat().st_ino, ino)

    def test_exclusive_create_and_atomic_append(self):
        barrier = threading.Barrier(3)
        mounts = [self.a, self.b, self.c]

        def compete(path: Path) -> bool:
            barrier.wait(timeout=TIMEOUT)
            with (path / "events").open("ab", buffering=0) as log:
                for i in range(80):
                    log.write(f"{path.name} {i}\n".encode())
            try:
                with (path / "index.lock").open("x") as output:
                    output.write(path.name)
            except FileExistsError:
                return False
            return True

        with concurrent.futures.ThreadPoolExecutor(3) as threads:
            self.assertEqual(sum(threads.map(compete, mounts)), 1)
        expected = [f"{mount.name} {i}" for mount in mounts for i in range(80)]
        self.assertCountEqual((self.b / "events").read_text().splitlines(), expected)

    def test_directory_cookies_across_pages(self):
        names = [f"entry-{i:04d}-" + "a" * 96 for i in range(800)]
        for name in names:
            (self.root / name).touch()
        for mount in (self.a, self.b):
            self.assertCountEqual(os.listdir(mount), names)

    def test_blocking_and_nonblocking_locks(self):
        (self.a / "lock").touch()
        for lock in (fcntl.flock, fcntl.lockf):
            with (self.a / "lock").open("r+") as f, (self.b / "lock").open("r+") as g:
                lock(f, fcntl.LOCK_EX)
                with self.assertRaises(BlockingIOError):
                    lock(g, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with concurrent.futures.ThreadPoolExecutor(1) as other:
                    waiting = other.submit(lock, g, fcntl.LOCK_EX)
                    try:
                        with self.assertRaises(TimeoutError):
                            waiting.result(0.05)
                        (self.b / "while-waiting").touch()
                    finally:
                        lock(f, fcntl.LOCK_UN)
                    waiting.result(TIMEOUT)
                    lock(g, fcntl.LOCK_UN)

    def test_native_and_mount_locks_conflict(self):
        (self.a / "lock").touch()
        for lock in (fcntl.flock, fcntl.lockf):
            with (
                (self.root / "lock").open("r+") as host,
                (self.a / "lock").open("r+") as guest,
            ):
                for holder, other in ((host, guest), (guest, host)):
                    lock(holder, fcntl.LOCK_EX)
                    with self.assertRaises(BlockingIOError):
                        lock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    lock(holder, fcntl.LOCK_UN)
                    lock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    lock(other, fcntl.LOCK_UN)

    def test_disconnect_releases_locks(self):
        f = os.open(self.a / "pending", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.lockf(f, fcntl.LOCK_EX)
            fcntl.flock(f, fcntl.LOCK_EX)
            self.first.kill()
            self.first.wait(timeout=TIMEOUT)
            subprocess.run(
                ["fusermount3", "-uz", "--", self.a], check=True, timeout=TIMEOUT
            )
            fresh, _ = self.mount("new", self.sock)
            with (fresh / "pending").open("r+") as second:
                fcntl.lockf(second, fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(second, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            with contextlib.suppress(OSError):
                os.close(f)

    def test_git_and_build(self):
        # A test launched from a hook must never initialize the caller's repository.
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}

        def git(cwd: Path, *args: str) -> str:
            command = [
                "git",
                "-c",
                f"safe.directory={cwd}",
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.test",
                "-c",
                "commit.gpgSign=false",
                "-c",
                "core.hooksPath=/dev/null",
                *args,
            ]
            return subprocess.check_output(
                command,
                cwd=cwd,
                env=env,
                text=True,
                timeout=TIMEOUT,
                stderr=subprocess.PIPE,
            )

        git(self.a, "init", "--quiet")
        data = os.urandom(600_000)
        (self.a / "sample").write_bytes(data)
        git(self.b, "add", "sample")
        git(self.c, "commit", "--quiet", "-m", "test")
        git(self.a, "fsck", "--strict")
        self.assertEqual(git(self.b, "status", "--porcelain"), "")
        self.assertEqual((self.c / "sample").read_bytes(), data)
        # Git's index lock is an exclusive file. An abandoned lock is owned
        # by its creator even when Git is running through a different mount.
        (self.a / "tracked").write_text("change")
        for holder, writer in ((self.root, self.b), (self.a, self.root)):
            lock = holder / ".git" / "index.lock"
            with lock.open("xb") as file:
                file.write(b"held")
            with self.assertRaises(subprocess.CalledProcessError):
                git(writer, "add", "tracked")
            self.assertEqual(lock.read_bytes(), b"held")
            self.assertEqual(git(self.c, "ls-files", "tracked"), "")
            lock.unlink()
        git(self.root, "add", "tracked")
        self.assertEqual(git(self.b, "ls-files", "tracked"), "tracked\n")
        (self.b / "Makefile").write_text("output: sample\n\tcp sample output\n")
        subprocess.run(["make", "--silent"], cwd=self.c, check=True, timeout=TIMEOUT)
        self.assertEqual((self.a / "output").read_bytes(), data)


if __name__ == "__main__":
    cases = {"protocol": Protocol, "mounted": Mounted}
    unittest.main(argv=[sys.argv[0], cases[sys.argv[2]].__name__], verbosity=2)
