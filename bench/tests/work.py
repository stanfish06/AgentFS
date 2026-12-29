"""Random work in a folder, as agents and their tools do it, and what is there after it."""

import ctypes
import errno
import fcntl
import hashlib
import os
import random
import shutil
import stat
import struct
from collections.abc import Callable
from pathlib import Path
from typing import NamedTuple

from .daemon import XFS

NAME_TO_HANDLE_AT = ctypes.CDLL(None, use_errno=True).name_to_handle_at if XFS else None


class File(NamedTuple):
    inode: int | bytes
    kind: str
    # A digest for files and the target for links
    content: str
    # Permissions, owner, group and extended attributes
    attributes: tuple[object, ...]


# By path
Tree = dict[str, File]

NO_CHECKSUMS, IMMUTABLE = 0x00800000, 0x10


def is_text(content: bytes) -> bool:
    """As git sees it, and with something in it."""
    return content != b"" and 0 not in content[:8000]


def look(folder: Path) -> Tree:
    """Everything below a folder."""
    return {
        str((here / name).relative_to(folder)): look_at(here / name)
        for here, folders, files in folder.walk()
        for name in folders + files
    }


def without_inodes(tree: Tree) -> dict[str, tuple[object, ...]]:
    return {path: file[1:] for path, file in tree.items()}


def identity(path: Path, info: os.stat_result) -> int | bytes:
    """Btrfs preserves inode numbers. On XFS compare the kernel's opaque file
    handle, including its generation, with that stored on each reflink clone."""
    if NAME_TO_HANDLE_AT is None:
        return info.st_ino
    try:
        return os.getxattr(path, "trusted.agentfs.origin", follow_symlinks=False)
    except OSError as error:
        if error.errno != errno.ENODATA:
            raise
    # Newly created live entries have no saved origin yet. Ask Linux for it
    # without following symlinks. The prefix is handle_bytes and handle_type.
    handle = ctypes.create_string_buffer(8 + 128)
    struct.pack_into("I", handle, 0, 128)
    mount = ctypes.c_int()
    at_fdcwd, at_handle_fid = -100, 0x200
    if NAME_TO_HANDLE_AT(at_fdcwd, os.fsencode(path), handle, ctypes.byref(mount), at_handle_fid):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), path)
    return handle.raw[: 8 + struct.unpack_from("I", handle)[0]]


def look_at(path: Path) -> File:
    info = path.lstat()
    inode = identity(path, info)
    if stat.S_ISLNK(info.st_mode):
        return File(inode, "link", str(path.readlink()), (info.st_uid, info.st_gid))
    kind = {stat.S_IFREG: "file", stat.S_IFDIR: "folder"}.get(stat.S_IFMT(info.st_mode), "other")
    names = sorted(name for name in os.listxattr(path) if not name.startswith("trusted."))
    values = tuple((name, os.getxattr(path, name)) for name in names)
    content = ""
    if kind == "file":
        with path.open("rb") as file:
            content = hashlib.file_digest(file, "sha256").hexdigest()
    attributes = (stat.S_IMODE(info.st_mode), info.st_uid, info.st_gid, values)
    return File(inode, kind, content, attributes)


def set_flag(path: Path, flag: int) -> None:
    """What `chattr` does. 0 clears all flags."""
    set_flags = 0x40086602
    with path.open("rb") as file:
        fcntl.ioctl(file, set_flags, struct.pack("l", flag))


def lines(**changed: str) -> str:
    """Twenty lines, some of them changed. `l3="x"` changes the third."""
    return "".join(changed.get(f"l{number}", f"line {number}") + "\n" for number in range(1, 21))


def write(folder: Path, files: dict[str, str]) -> None:
    for name, text in files.items():
        (folder / name).parent.mkdir(parents=True, exist_ok=True)
        (folder / name).write_text(text)


class Worker:
    """Does random things in a folder."""

    def __init__(self, folder: Path, seed: int) -> None:
        self.folder, self.random, self.made = folder, random.Random(seed), 0
        self.folders: list[Path] = []
        self.files: list[Path] = []

    def work(self, count: int) -> None:
        for _ in range(count):
            walked = list(self.folder.walk())
            self.folders = [here / name for here, names, _ in walked for name in names]
            found = [here / name for here, _, names in walked for name in names]
            self.files = [path for path in found if path.is_file() and not path.is_symlink()]
            self.random.choice(self.actions())()

    def actions(self) -> list[Callable[[], None]]:
        actions: list[Callable[[], None]] = [self.create] * 4 + [self.link, self.pipe]
        if len(self.files) > 5:
            actions += [self.edit, self.save, self.change_attributes] * 2
            actions += [self.move, self.swap, self.delete, self.hard_link]
        if len(self.folders) > 3:
            actions += [self.move_folder] * 2 + [self.delete_folder, self.replace_folder]
        return actions

    def new(self, kind: str) -> Path:
        """An unused path. Names can hold anything but a slash and zero."""
        while True:
            self.made += 1
            end = self.random.choice(["", "", "", " x", "\n", '"', "\udce9", "é"])
            path = self.random.choice([self.folder, *self.folders]) / f"{kind}{self.made}{end}"
            if not path.exists(follow_symlinks=False):
                return path

    def content(self) -> bytes:
        if self.random.random() < 0.5:
            return self.random.randbytes(self.random.choice([0, 10, 5000, 40000]))
        return b"".join(self.line() for _ in range(self.random.choice([3, 30])))

    def line(self) -> bytes:
        return b"%d\n" % self.random.randrange(10**9)

    def change(self, content: bytes) -> bytes | None:
        """Another line in a text, so that two views can change different ones."""
        if not is_text(content):
            return None
        lines = content.splitlines(keepends=True)
        lines[self.random.randrange(len(lines))] = self.line()
        return b"".join(lines)

    def busy_file(self) -> Path:
        """Often one of a few, so that several views change the same ones."""
        few = sorted(self.files, key=lambda path: path.name)[:5]
        return self.random.choice(few if self.random.random() < 0.5 else self.files)

    def create(self) -> None:
        path = self.new("file")
        if self.random.random() < 0.3:
            path.mkdir()
            path /= "first"
        path.write_bytes(self.content())

    def edit(self) -> None:
        with self.busy_file().open("r+b") as file:
            text = self.change(file.read())
            file.seek(0 if text else self.random.randrange(100))
            file.write(text or self.random.randbytes(50))
            if text or self.random.random() < 0.2:
                file.truncate()

    def save(self) -> None:
        """Write a new file and rename it over the old one, as editors do."""
        path = self.busy_file()
        temporary = path.with_name("temporary")
        temporary.write_bytes(self.change(path.read_bytes()) or self.random.randbytes(3000))
        temporary.replace(path)

    def link(self) -> None:
        self.new("link").symlink_to("nowhere")

    def pipe(self) -> None:
        os.mkfifo(self.new("pipe"))

    def hard_link(self) -> None:
        self.new("name").hardlink_to(self.random.choice(self.files))

    def move(self) -> None:
        self.random.choice(self.files).rename(self.new("moved"))

    def swap(self) -> None:
        one, two = self.random.sample(self.files, 2)
        between = one.with_name("between")
        one.rename(between)
        two.rename(one)
        between.rename(two)

    def delete(self) -> None:
        self.random.choice(self.files).unlink()

    def change_attributes(self) -> None:
        path = self.random.choice(self.files + self.folders)
        match self.random.randrange(3):
            case 0:
                path.chmod(self.random.choice([0o700, 0o755, 0o644]))
            case 1:
                os.chown(path, self.random.choice([0, 1000]), 1000)
            case 2:
                os.setxattr(path, "user.note", self.random.randbytes(4))

    def move_folder(self) -> None:
        source, target = self.random.choice(self.folders), self.new("folder")
        if not target.is_relative_to(source):
            source.rename(target)

    def delete_folder(self) -> None:
        shutil.rmtree(self.random.choice(self.folders))

    def replace_folder(self) -> None:
        """Delete a folder and write some of it again, as generators do."""
        path = self.random.choice(self.folders)
        names = [each.name for each in path.iterdir() if each.is_file() and not each.is_symlink()]
        shutil.rmtree(path)
        path.mkdir()
        for name in names[:3]:
            (path / name).write_bytes(self.random.randbytes(100))


class Marker(Worker):
    """Marks every file and folder, so that a test knows which is which in every view.

    The mark is an attribute, and for a link it is the target. Uses no name twice, but other
    views may use the same ones. A file both moved and saved between two checkpoints counts as
    a new one, because btrfs cannot tell.
    """

    marks = 0

    def __init__(self, folder: Path, seed: int, names: list[str] | None = None) -> None:
        super().__init__(folder, seed)
        self.used, self.moved, self.saved = set[str](), set[str](), set[str]()
        # Views that share this list often use the same names
        self.names = names if names is not None else []

    def checkpoint(self) -> None:
        """Call this when the view was saved."""
        self.moved.clear()
        self.saved.clear()

    @classmethod
    def new_mark(cls) -> str:
        cls.marks += 1
        return f"mark {cls.marks}"

    def mark(self, path: Path, mark: str | None = None) -> str:
        mark = mark or self.new_mark()
        if path.is_symlink():
            path.unlink()
            path.symlink_to(mark)
        else:
            os.setxattr(path, "user.mark", mark.encode())
        return mark

    def actions(self) -> list[Callable[[], None]]:
        # A file with two names would have one mark, and a pipe can have none
        others = (self.pipe, self.hard_link, self.replace_folder)
        return [action for action in super().actions() if action not in others]

    def new(self, kind: str) -> Path:
        while True:
            name = f"{kind}{self.random.randrange(400)}"
            if self.names and self.random.random() < 0.3:
                name = self.random.choice(self.names)
            if name not in self.used:
                self.used.add(name)
                self.names.append(name)
                return self.random.choice([self.folder, *self.folders]) / name

    def create(self) -> None:
        path = self.new("file")
        if self.random.random() < 0.3:
            path.mkdir()
        else:
            path.write_bytes(self.content())
        self.mark(path)

    def link(self) -> None:
        self.new("link").symlink_to(self.new_mark())

    def save(self) -> None:
        path = self.busy_file()
        mark = mark_of(path)
        temporary = path.with_name("temporary")
        temporary.write_bytes(self.change(path.read_bytes()) or self.random.randbytes(3000))
        if mark in self.moved:
            mark = self.new_mark()
        self.saved.add(mark)
        self.mark(temporary, mark)
        temporary.replace(path)

    def note_move(self, path: Path) -> None:
        if mark_of(path) in self.saved:
            self.mark(path)
        self.moved.add(mark_of(path))

    def move(self) -> None:
        path = self.random.choice(self.files)
        self.note_move(path)
        path.rename(self.new("moved"))

    def swap(self) -> None:
        one, two = self.random.sample(self.files, 2)
        self.note_move(one)
        self.note_move(two)
        between = one.with_name("between")
        one.rename(between)
        two.rename(one)
        between.rename(two)


def mark_of(path: Path) -> str:
    return str(path.readlink()) if path.is_symlink() else os.getxattr(path, "user.mark").decode()
