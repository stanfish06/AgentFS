"""Git in views, as agents use it, and what a rebase has to make of two repositories."""

import hashlib
import os
import random
import subprocess
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from .daemon import AGENT, Daemon
from .work import lines, write

# As in a sandbox, the view has the same path for everybody. An agent cannot reach the store.
ENTER = f"""mount --bind "$0" /tmp && cd /tmp &&
exec setpriv --reuid={AGENT} --regid={AGENT} --clear-groups "$@" """
SETTINGS = {
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_CONFIG_SYSTEM": "/dev/null",
    # Looking at a view does not change it
    "GIT_OPTIONAL_LOCKS": "0",
    "GIT_AUTHOR_NAME": "Agent",
    "GIT_AUTHOR_EMAIL": "agent@localhost",
    "GIT_COMMITTER_NAME": "Agent",
    "GIT_COMMITTER_EMAIL": "agent@localhost",
    "GIT_EDITOR": "true",
    "PATH": os.environ["PATH"],
}


def in_view(view: Path, *command: str) -> subprocess.CompletedProcess[str]:
    """Run a command as an agent in a sandbox would."""
    return subprocess.run(
        ["unshare", "--mount", "sh", "-c", ENTER, view, *command],
        env=SETTINGS,
        capture_output=True,
        text=True,
        check=False,
    )


def git(view: Path, *command: str) -> str:
    """Run a command that has to work. Returns its output without the last line end."""
    done = in_view(view, "git", *command)
    assert done.returncode == 0, f"git {command}: {done.stdout}{done.stderr}"
    return done.stdout.rstrip("\n")


def can_git(view: Path, *command: str) -> bool:
    return in_view(view, "git", *command).returncode == 0


def commit(view: Path, message: str, files: dict[str, str] | None = None) -> str:
    """Write files and commit all that changed. Returns the ID of the commit."""
    write(view, files or {})
    for each in files or {}:
        os.chown(view / each, AGENT, AGENT)
    git(view, "add", "--all")
    git(view, "commit", "--quiet", "--allow-empty", "--message", message)
    return git(view, "rev-parse", "HEAD")


def make_project(daemon: Daemon, files: dict[str, str]) -> Path:
    """A workspace whose first view has a repository with one commit."""
    daemon.call("create", uid=AGENT, gid=AGENT)
    main = daemon.view()
    git(main, "init", "--quiet", "--initial-branch", "main")
    commit(main, "first", files)
    return main


def start(daemon: Daemon) -> Path:
    """A project and a branch of it."""
    make_project(daemon, {"a": lines(), "b": lines()})
    return daemon.branch("child")


# Mode and object of each path
Entries = dict[str, tuple[str, str]]


@dataclass(frozen=True)
class State:
    """What git knows in a view."""

    # Null when HEAD names a commit itself, or when there is no commit yet
    branch: str | None
    commit: str | None
    # References that name another one start with "ref: "
    references: dict[str, str]
    # The files of HEAD, those of the index, and those in the view. The index is null when some
    # files wait to be merged.
    files: Entries
    staged: Entries | None
    here: Entries
    # Paths with changes that are not in a commit
    dirty: set[str]
    stashes: list[str]
    settings: dict[str, list[str]]
    # Every commit that HEAD, a stash or a reference leads to, but not only one to a remote
    commits: set[str]


def read_files(view: Path) -> Entries:
    """The files of the project, named as git would name them."""
    found = Entries()
    for here, folders, names in view.walk():
        folders[:] = [each for each in folders if each != ".git"]
        for path in (here / name for name in names):
            data = os.fsencode(path.readlink()) if path.is_symlink() else path.read_bytes()
            value = hashlib.sha1(b"blob %d\0" % len(data) + data, usedforsecurity=False)
            mode = "120000" if path.is_symlink() else "100644"
            if mode == "100644" and path.stat().st_mode & 0o100:
                mode = "100755"
            found[str(path.relative_to(view))] = (mode, value.hexdigest())
    return found


def read_state(view: Path) -> State:
    def ask(*command: str) -> str:
        """Nothing when the command fails."""
        done = in_view(view, "git", *command)
        return done.stdout.rstrip("\n") if done.returncode == 0 else ""

    references = dict[str, str]()
    for line in git(view, "for-each-ref", "--format=%(refname) %(objectname) %(symref)").split(
        "\n"
    ):
        if line:
            name, value, target = line.split(" ")
            references[name] = f"ref: {target}" if target else value
    commit = ask("rev-parse", "--quiet", "--verify", "HEAD") or None
    files, staged = Entries(), Entries()
    for entry in ask("ls-tree", "-r", "-z", "HEAD").split("\0")[:-1]:
        about, path = entry.split("\t")
        files[path] = (about.split(" ")[0], about.split(" ")[2])
    is_merged = True
    for entry in git(view, "ls-files", "--stage", "-z").split("\0")[:-1]:
        about, path = entry.split("\t")
        mode, value, stage = about.split(" ")
        staged[path] = (mode, value)
        is_merged &= stage == "0"
    stashes = ask("log", "-g", "--format=%H", "refs/stash", "--").split()
    kept = ["--exclude=refs/remotes/*", "--all", *stashes, *([commit] if commit else [])]
    status = git(view, "status", "--porcelain", "--no-renames", "--untracked-files=all", "-z")
    settings = dict[str, list[str]]()
    for entry in git(view, "config", "--local", "--list", "-z").split("\0")[:-1]:
        key, _, value = entry.partition("\n")
        settings.setdefault(key, []).append(value)
    return State(
        branch=ask("symbolic-ref", "--quiet", "HEAD") or None,
        commit=commit,
        references=references,
        files=files,
        staged=staged if is_merged else None,
        here=read_files(view),
        dirty={entry[3:] for entry in status.split("\0")[:-1]},
        stashes=stashes,
        settings=settings,
        commits=set(ask("rev-list", *kept).split()),
    )


class Coder:
    """Does random things with git and the files in a view."""

    def __init__(self, view: Path, seed: int, name: str) -> None:
        self.view, self.random, self.name, self.made = view, random.Random(seed), name, 0

    def git(self, *command: str) -> bool:
        return can_git(self.view, *command)

    def work(self, count: int) -> None:
        for _ in range(count):
            self.random.choice(self.actions())()

    def files(self) -> list[Path]:
        return [self.view / path for path in read_files(self.view)]

    def actions(self) -> list[Callable[[], object]]:
        return [
            *[self.edit] * 6,
            *[self.create] * 2,
            self.move,
            self.delete,
            self.change_mode,
            self.link,
            *[self.commit_all] * 6,
            self.add_some,
            lambda: self.git("commit", "--quiet", "--message", self.new_name()),
            lambda: self.git("commit", "--quiet", "--amend", "--no-edit"),
            lambda: self.git("branch", self.a_branch()),
            lambda: self.git("branch", "--delete", "--force", self.a_branch()),
            self.rename_branch,
            lambda: self.git("switch", "--quiet", "--create", self.a_branch()),
            *[lambda: self.git("switch", "--quiet", self.a_branch())] * 2,
            lambda: self.git("switch", "--quiet", "--detach"),
            self.merge,
            lambda: self.git("reset", "--quiet", "--hard", "HEAD~1"),
            lambda: self.git("reset", "--quiet", "--soft", "HEAD~1"),
            lambda: self.git("tag", *self.random.choice([[], ["--force"]]), self.a_tag()),
            lambda: self.git("tag", "--delete", self.a_tag()),
            lambda: self.git("notes", "add", "--force", "--message", self.new_name()),
            lambda: self.git("update-ref", "refs/remotes/origin/main", "HEAD"),
            lambda: self.git("stash", "push", "--quiet", "--include-untracked"),
            self.unstash,
            self.set_something,
            lambda: self.git("pack-refs", "--all"),
            lambda: self.git("gc", "--quiet", "--prune=now"),
            lambda: self.git("commit-graph", "write", "--reachable", "--split"),
            lambda: self.git("multi-pack-index", "write"),
        ]

    def new_name(self) -> str:
        self.made += 1
        return f"{self.name}{self.made}"

    def a_branch(self) -> str:
        return self.random.choice(["main", "one", "one/more", "two", "three/a", "three/b"])

    def a_tag(self) -> str:
        return self.random.choice(["v1", "v2", "v3"])

    def give(self, path: Path) -> None:
        for each in (path, *path.parents):
            if each == self.view:
                break
            os.chown(each, AGENT, AGENT, follow_symlinks=False)

    def edit(self) -> None:
        files = [path for path in self.files() if not path.is_symlink()]
        if files:
            path = self.random.choice(files)
            text = path.read_text().splitlines()
            text[self.random.randrange(len(text))] = self.new_name()
            path.write_text("\n".join(text) + "\n")

    def create(self) -> None:
        path = self.view / self.random.choice(["", "docs", "src", "src/deep"]) / self.new_name()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(lines(l1=self.new_name(), l2=self.new_name()))
        self.give(path)

    def move(self) -> None:
        files = self.files()
        if files:
            path = self.random.choice(files)
            path.rename(path.with_name(self.new_name()))

    def delete(self) -> None:
        files = self.files()
        if len(files) > 3:
            self.random.choice(files).unlink()

    def change_mode(self) -> None:
        files = [path for path in self.files() if not path.is_symlink()]
        if files:
            path = self.random.choice(files)
            path.chmod(path.stat().st_mode ^ 0o111)

    def link(self) -> None:
        """A new link, or one in the place of another or of a file"""
        files = self.files()
        places = [*[path for path in files if path.is_symlink()] * 3, *files[:1]]
        path = self.random.choice([self.view / self.new_name(), *places])
        path.unlink(missing_ok=True)
        path.symlink_to(self.new_name())
        self.give(path)

    def rename_branch(self) -> None:
        old = self.a_branch()
        new = f"{old}/more" if self.random.random() < 0.5 else old.split("/")[0]
        self.git("branch", "--move", old, new)

    def commit_all(self) -> None:
        self.git("add", "--all")
        self.git("commit", "--quiet", "--message", self.new_name())

    def add_some(self) -> None:
        files = self.files()
        if files:
            path = self.random.choice(files)
            self.git("add", "--all", str(path.relative_to(self.view)))

    def merge(self) -> None:
        if not self.git("merge", "--quiet", "--message", self.new_name(), self.a_branch()):
            self.git("merge", "--abort")

    def unstash(self) -> None:
        if not self.git("stash", "pop", "--quiet"):
            self.git("reset", "--quiet", "--hard")

    def set_something(self) -> None:
        key = f"agent.{self.random.choice('abc')}"
        change = self.random.choice([["set", key, self.new_name()], ["unset", "--all", key]])
        self.git("config", *change)
