"""Random work in a folder, as agents and their tools do it, and what is there after it."""

import fcntl
import hashlib
import os
import random
import shutil
import stat
import struct
from pathlib import Path
from typing import NamedTuple


class File(NamedTuple):
    inode: int
    kind: str
    # A digest for files and the target for links
    content: str
    # Permissions, owner, group and extended attributes
    attributes: tuple[object, ...]


# By path
Tree = dict[str, File]

NO_CHECKSUMS, IMMUTABLE = 0x00800000, 0x10


def look(folder: Path) -> Tree:
    """Everything below a folder."""
    return {
        str((here / name).relative_to(folder)): look_at(here / name)
        for here, folders, files in folder.walk()
        for name in folders + files
    }


def look_at(path: Path) -> File:
    info = path.lstat()
    if stat.S_ISLNK(info.st_mode):
        return File(info.st_ino, "link", str(path.readlink()), (info.st_uid, info.st_gid))
    kind = {stat.S_IFREG: "file", stat.S_IFDIR: "folder"}.get(stat.S_IFMT(info.st_mode), "other")
    names = sorted(name for name in os.listxattr(path) if not name.startswith("trusted."))
    values = tuple((name, os.getxattr(path, name)) for name in names)
    content = ""
    if kind == "file":
        with path.open("rb") as file:
            content = hashlib.file_digest(file, "sha256").hexdigest()
    attributes = (stat.S_IMODE(info.st_mode), info.st_uid, info.st_gid, values)
    return File(info.st_ino, kind, content, attributes)


def set_flag(path: Path, flag: int) -> None:
    """What `chattr` does. 0 clears all flags."""
    set_flags = 0x40086602
    with path.open("rb") as file:
        fcntl.ioctl(file, set_flags, struct.pack("l", flag))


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
            actions = [self.create] * 4 + [self.link, self.pipe]
            if len(self.files) > 5:
                actions += [self.edit, self.save, self.change_attributes] * 2
                actions += [self.move, self.swap, self.delete, self.hard_link]
            if len(self.folders) > 3:
                actions += [self.move_folder] * 2 + [self.delete_folder, self.replace_folder]
            self.random.choice(actions)()

    def new(self, kind: str) -> Path:
        """An unused path. Names can hold anything but a slash and zero."""
        while True:
            self.made += 1
            end = self.random.choice(["", "", "", " x", "\n", '"', "\udce9", "é"])
            path = self.random.choice([self.folder, *self.folders]) / f"{kind}{self.made}{end}"
            if not path.exists(follow_symlinks=False):
                return path

    def create(self) -> None:
        path = self.new("file")
        if self.random.random() < 0.3:
            path.mkdir()
            path /= "first"
        path.write_bytes(self.random.randbytes(self.random.choice([0, 10, 5000, 40000])))

    def edit(self) -> None:
        with self.random.choice(self.files).open("r+b") as file:
            file.seek(self.random.randrange(100))
            file.write(self.random.randbytes(50))
            if self.random.random() < 0.2:
                file.truncate()

    def save(self) -> None:
        """Write a new file and rename it over the old one, as editors do."""
        path = self.random.choice(self.files)
        temporary = path.with_name("temporary")
        temporary.write_bytes(self.random.randbytes(3000))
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
