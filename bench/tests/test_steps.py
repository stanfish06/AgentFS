"""Merge steps: programs that put two versions of a file together during a rebase."""

import json
import os
import signal
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

import pytest

from .daemon import AGENT, REAL_ROOT, Daemon, Sandbox, refused, wait_for
from .work import lines, look, look_at, write

if not REAL_ROOT:
    pytest.skip("the daemon needs real root", allow_module_level=True)

NOBODY = 65534


def shell(script: str) -> list[str]:
    return ["sh", "-c", script]


def fork(daemon: Daemon, base: dict[str, str], own: dict[str, str], their: dict[str, str]) -> Path:
    """A branch with files that both sides changed. Its own changes are not saved."""
    daemon.call("create", uid=AGENT, gid=AGENT)
    write(daemon.view(), base)
    child = daemon.branch("child")
    write(child, own)
    write(daemon.view(), their)
    daemon.call("checkpoint", view="main")
    return child


def by_path(answer: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return {conflict["path"]: conflict for conflict in answer["conflicts"]}


def processes_of(user: int) -> list[str]:
    found = []
    for each in Path("/proc").glob("[0-9]*"):
        try:
            if each.stat().st_uid == user:
                found.append((each / "cmdline").read_text())
        except FileNotFoundError:
            continue
    return found


def test_lines(daemon: Daemon) -> None:
    child = fork(
        daemon,
        {"text": lines(), "moved": lines(), "same place": lines(), "binary": "a\0" + lines()},
        {
            "text": lines(l15="child"),
            "moved": lines(l15="child"),
            "same place": lines(l3="child", l15="child"),
            "binary": "a\0" + lines(l15="child"),
        },
        {
            "text": lines(l3="main"),
            "moved": lines(l3="main"),
            "same place": lines(l3="main"),
            "binary": "a\0" + lines(l3="main"),
        },
    )
    (child / "text").chmod(0o750)
    os.chown(child / "text", AGENT, AGENT)
    (child / "moved").rename(child / "folder")
    before = look(child)
    answer = daemon.call("rebase", view="child")
    assert (child / "text").read_text() == lines(l3="main", l15="child")
    assert (child / "folder").read_text() == lines(l3="main", l15="child")
    assert (child / "text").stat().st_mode & 0o777 == 0o750
    assert (child / "text").stat().st_uid == AGENT
    assert sorted(answer["merged"]) == ["folder", "text"]
    assert answer["files"] == {"added": 0, "changed": 2, "moved": 0, "deleted": 0}

    conflicts = by_path(answer)
    assert conflicts.keys() == {"same place", "binary"}
    # What the step could do lies next to the versions, with markers for the rest
    assert conflicts["same place"]["merged"] and not conflicts["binary"]["merged"]
    folder = Path(conflicts["same place"]["folder"])
    assert {each.name for each in folder.iterdir()} == {"base", "own", "their", "merged"}
    marked = "<<<<<<< child\nchild\n=======\nmain\n>>>>>>> main@2"
    assert (folder / "merged").read_text() == lines(l3=marked, l15="child")
    assert look_at(folder / "merged").attributes == look_at(child / "same place").attributes
    for name in ("same place", "binary"):
        assert look(child)[name] == before[name]

    # Only what the rebase wrote is new, and the log has nothing about the first try
    assert [(each["op"], each["from"]) for each in daemon.call("log", view="child")] == [
        ("checkpoint", "main@1"),
        ("rebase", daemon.call("checkpoints", view="child")[0]["checkpoint"]),
    ]
    write(child, {"same place": lines(l3="both", l15="child")})
    daemon.call("resolve", view="child")
    assert daemon.call("merge", view="child")["files"]["changed"] == 3
    assert (daemon.view() / "text").read_text() == lines(l3="main", l15="child")
    assert daemon.leftovers() == []


def test_result_like_one_side(daemon: Daemon) -> None:
    """The branch already has what the parent changed."""
    both, main = lines(l3="main", l15="child"), lines(l3="main")
    child = fork(
        daemon, {"a": lines(), "b": lines()}, {"a": both, "b": main}, {"a": main, "b": both}
    )
    before = look(child)
    answer = daemon.call("rebase", view="child")
    assert answer["merged"] == [] and answer["conflicts"] == []
    assert look(child)["a"] == before["a"]
    assert (child / "b").read_text() == both


def test_keys(daemon: Daemon) -> None:
    """Both sides add a dependency in the same line, where git finds a conflict."""

    def package(version: str = "1", **dependencies: str) -> str:
        return json.dumps({"version": version, "dependencies": dependencies}, indent=2)

    def cargo(**dependencies: str) -> str:
        return "\n".join(["[dependencies]", *(f'{k} = "{v}"' for k, v in dependencies.items()), ""])

    def compose(*services: str) -> str:
        return "\n".join(["services:", *(f"  {name}:\n    image: {name}" for name in services), ""])

    def table(*rows: str, header: str = "id,name") -> str:
        return "\n".join([header, *rows, ""])

    base, own, their = package(b="1"), package(b="1", c="1"), package(b="1", d="1")
    names = ["web/package.json", "tsconfig.jsonc", "lines/a.json", "a.ipynb"]
    child = fork(
        daemon,
        {
            **dict.fromkeys(names, base),
            "Cargo.toml": cargo(b="1"),
            **dict.fromkeys(["compose.yaml", "ci.yml"], compose("b")),
            "a.csv": table("1,b"),
            "a.tsv": table("1\tb", header="id\tname"),
            "clash.json": base,
            "broken.json": lines(),
        },
        {
            **dict.fromkeys(names, own),
            "Cargo.toml": cargo(b="1", c="1"),
            **dict.fromkeys(["compose.yaml", "ci.yml"], compose("b", "c")),
            "a.csv": table("1,b", "2,c"),
            "a.tsv": table("1\tb", "2\tc", header="id\tname"),
            "clash.json": package("2", b="1", c="1"),
        },
        {
            **dict.fromkeys(names, their),
            "Cargo.toml": cargo(b="1", d="1"),
            **dict.fromkeys(["compose.yaml", "ci.yml"], compose("b", "d")),
            "a.csv": table("1,b,5", "3,d,6", header="id,name,size"),
            "a.tsv": table("1\tb", "3\td", header="id\tname"),
            "clash.json": package("3", b="1", d="1"),
        },
    )
    write(child, {"broken.json": lines(l15="child")})
    write(daemon.view(), {"broken.json": lines(l3="main")})
    daemon.call("checkpoint", view="main")
    rules = [
        {"path": "lines/*", "run": ["git", "merge-file", "%A", "%O", "%B"]},
        {"path": "*.ipynb", "run": ["agentfs", "merge-keys", "json", "%O", "%A", "%B"]},
    ]
    daemon.call("rules", rules=rules)
    answer = daemon.call("rebase", view="child")
    both = package(b="1", c="1", d="1")
    merged = ["Cargo.toml", "a.csv", "a.ipynb", "a.tsv", "broken.json", "ci.yml", "compose.yaml"]
    assert answer["merged"] == [*merged, "tsconfig.jsonc", "web/package.json"]
    for name in ("web/package.json", "tsconfig.jsonc", "a.ipynb"):
        assert (child / name).read_text() == both
    assert (child / "Cargo.toml").read_text() == cargo(b="1", c="1", d="1")
    assert (child / "compose.yaml").read_text() == compose("b", "c", "d")
    assert (child / "ci.yml").read_text() == compose("b", "c", "d")
    assert (child / "a.csv").read_text() == table("1,b,5", "2,c,", "3,d,6", header="id,name,size")
    assert (child / "a.tsv").read_text() == table("1\tb", "2\tc", "3\td", header="id\tname")
    assert (child / "broken.json").read_text() == lines(l3="main", l15="child")
    conflicts = by_path(answer)
    assert conflicts.keys() == {"clash.json", "lines/a.json"}
    clash = conflicts["clash.json"]
    assert clash["message"] == 'version: "2" in child, "3" in main@3'
    assert (Path(clash["folder"]) / "merged").read_text() == package("2", b="1", c="1", d="1")


def test_rules(daemon: Daemon) -> None:
    rules = [
        {"path": "*.list", "run": ["sort", "-u", "-o", "%A", "%A", "%B"]},
        {"path": "*.lock"},
        {
            "path": "data/**",
            "run": [*shell('printf "%%s;" "$@" > %A'), "sh", "%P", "%L", "%S", "%X", "%Y", "%x"],
        },
        {"path": "*.part", "run": shell("echo half > %A; echo 'cannot do more'; exit 1")},
        {"path": "*.crash", "run": shell("echo broken > %A; printf 'a \\377'; exit 200")},
        {"path": "*.missing", "run": ["agentfs-no-such-program", "%A"]},
        {"path": "*.slow", "run": shell("sleep 1000 & sleep 1000"), "seconds": 1},
        {"path": "*.gone", "run": shell("rm %A")},
        {"path": "*.link", "run": shell("ln -sf /etc/passwd %A")},
        {"path": "*.killed", "run": shell("kill -9 $$")},
    ]
    names = ["a.list", "a.lock", "data/x/y'", "a.part", "a.crash", "a.missing", "a.slow"]
    names += ["a.gone", "a.link", "a.killed"]
    child = fork(
        daemon,
        dict.fromkeys(names, "base\n"),
        dict.fromkeys(names, "own\0\n"),
        dict.fromkeys(names, "their\n"),
    )
    assert daemon.call("rules") == []
    given = [{"run": [], "seconds": 10, **rule} for rule in rules]
    assert daemon.call("rules", rules=rules) == given
    daemon.stop()
    daemon.start()
    assert daemon.call("rules") == given

    answer = daemon.call("rebase", view="child")
    assert processes_of(NOBODY) == []
    assert (child / "a.list").read_text() == "own\0\ntheir\n"
    assert (child / "data/x/y'").read_text() == "data/x/y';7;main@1;child;main@2;%x;"
    conflicts = by_path(answer)
    messages = {
        "a.lock": None,
        "a.part": "cannot do more",
        "a.crash": "exit code 200\na \\xff",
        "a.missing": "cannot start agentfs-no-such-program: FileNotFound",
        "a.slow": "stopped after 1 s",
        "a.gone": "the program left no file",
        "a.link": "the program left no file",
        "a.killed": "terminated with signal KILL",
    }
    assert {path: each["message"] for path, each in conflicts.items()} == messages
    assert [path for path, each in conflicts.items() if each["merged"]] == ["a.part"]
    assert (Path(conflicts["a.part"]["folder"]) / "merged").read_text() == "half\n"
    for path in conflicts:
        assert (child / path).read_text() == "own\0\n"
    assert daemon.leftovers() == []


@pytest.mark.parametrize(
    "rule",
    [
        {"path": "", "run": ["x"]},
        {"path": "docs/", "run": ["x"]},
        {"path": "x", "run": [""]},
        {"path": "x", "run": ["x\0"]},
        {"path": "x", "run": ["x"], "seconds": 0},
        {"path": "x", "run": ["x"], "seconds": 1000},
    ],
)
def test_wrong_rules(daemon: Daemon, rule: dict[str, Any]) -> None:
    daemon.call("create")
    assert refused(lambda: daemon.call("rules", rules=[rule])) == "InvalidRule"
    assert refused(lambda: daemon.call("rules", rules=[{"run": ["x"]}])) == "InvalidRequest"
    assert daemon.call("rules") == []


def test_rights_of_programs(daemon: Daemon) -> None:
    """They read what agents wrote, so they can reach only their own files."""
    script = f"""
        exec > new 2>&1
        id -u; id -G
        grep -E 'NoNewPrivs|CapEff' /proc/self/status
        tail -n +3 /proc/net/dev | cut -d: -f1
        cat {daemon.view()}/a; (echo > /dev/shm/x)
        pwd; ls ..; ls /tmp
        readlink /proc/self/fd/* > fds; grep -vE '^(/dev/null|/tmp/work/0/.*|/proc/.*)$' fds
        test -e /proc/1/exe || echo the runner is hidden; ls -d /proc/[0-9]* | wc -l
        env | cut -d= -f1 | grep -vE '^(PWD|SHLVL|_)$' | sort | tr '\\n' ' '
        mv new %A
    """
    child = fork(daemon, {"a": "1\n"}, {"a": "2\n"}, {"a": "3\n"})
    daemon.call("rules", rules=[{"path": "a", "run": shell(script)}])
    assert daemon.call("rebase", view="child")["merged"] == ["a"]
    said = (child / "a").read_text().splitlines()
    assert said[:2] == [str(NOBODY), str(NOBODY)]
    assert [line.split() for line in said[2:4]] == [
        ["CapEff:", "0000000000000000"],
        ["NoNewPrivs:", "1"],
    ]
    assert said[4].strip() == "lo"
    assert said[5].endswith("Permission denied")
    assert said[6].endswith("Read-only file system")
    # Its own folder, next to the file with its output and the list of jobs
    assert said[7:12] == ["/tmp/work/0", "0", "0.out", "jobs", "work"]
    names = "GIT_CEILING_DIRECTORIES GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM HOME LC_ALL PATH"
    # No other files are open, and of all processes it sees the runner and its own
    assert said[12] == "the runner is hidden" and int(said[13]) <= 4
    assert said[14].split() == names.split()


def test_links_left_by_a_program(daemon: Daemon) -> None:
    """The daemon can read everything, so it must not follow them."""
    secret = daemon.store / "secret"
    write(secret, {"own": "secret"})
    script = f"cd ..; mv 0 /tmp; ln -s {secret} 0; rm 0.out; ln -s {secret}/own 0.out"
    child = fork(daemon, {"a": "1\n"}, {"a": "own\n"}, {"a": "3\n"})
    daemon.call("rules", rules=[{"path": "a", "run": shell(script)}])
    conflict = by_path(daemon.call("rebase", view="child"))["a"]
    assert conflict["message"] == "the program left no file" and not conflict["merged"]
    assert (child / "a").read_text() == "own\n"


def rebase_with_changes(daemon: Daemon, changes: list[str]) -> dict[str, Any]:
    """Change a file each time a program works on it."""
    answers = []
    thread = threading.Thread(target=lambda: answers.append(daemon.call("rebase", view="child")))
    thread.start()
    work = daemon.store / "workspaces/w/steps/child"
    for number, text in enumerate(changes):
        wait_for(work / f"{number}/0/own")
        write(daemon.view("child"), {"a": text, "other": text})
    thread.join()
    return answers[0]


@pytest.mark.parametrize("times", [1, 2, 3])
def test_change_while_a_program_runs(daemon: Daemon, times: int) -> None:
    child = fork(daemon, {"a": "1\n"}, {"a": "own\n"}, {"a": "their\n"})
    slow = shell("sleep 1; cat %B >> %A")
    daemon.call("rules", rules=[{"path": "a", "run": slow}])
    sandbox = Sandbox("child")
    try:
        daemon.call("attach", view="child", cgroup=str(sandbox.cgroup))
        process = sandbox.run(["sh", "-c", "while :; do echo >> ticks; sleep 0.01; done"], child)
        answer = rebase_with_changes(daemon, [f"later {number}\n" for number in range(times)])
        # The sandbox goes on while a program sleeps
        assert answer["paused_us"] < 1_000_000 * times
        assert len((child / "ticks").read_text()) > 10 * times
        assert process.poll() is None
    finally:
        sandbox.close()
    last = f"later {times - 1}\n"
    assert (child / "other").read_text() == last
    if times < 3:
        assert (child / "a").read_text() == last + "their\n"
        assert answer["merged"] == ["a"] and answer["conflicts"] == []
    else:
        assert (child / "a").read_text() == last
        message = by_path(answer)["a"]["message"]
        assert message == "the file changed again and again while its program ran"
    assert daemon.leftovers() == []


def test_files_swapped_while_programs_run(daemon: Daemon) -> None:
    """They have the same content in the branch, so only their other versions differ."""
    child = fork(
        daemon,
        {"a": "a\n", "b": "b\n"},
        {"a": "own\n", "b": "own\n"},
        {"a": "their a\n", "b": "their b\n"},
    )
    daemon.call("rules", rules=[{"path": "*", "run": shell("sleep 0.5; cat %B >> %A")}])
    answers = []
    thread = threading.Thread(target=lambda: answers.append(daemon.call("rebase", view="child")))
    thread.start()
    wait_for(daemon.store / "workspaces/w/steps/child/0/1/own")
    (child / "a").rename(child / "between")
    (child / "b").rename(child / "a")
    (child / "between").rename(child / "b")
    thread.join()
    assert sorted(answers[0]["merged"]) == ["a", "b"]
    assert (child / "a").read_text() == "own\ntheir b\n"
    assert (child / "b").read_text() == "own\ntheir a\n"


def test_daemon_killed_while_a_program_runs(daemon: Daemon) -> None:
    child = fork(daemon, {"a": lines()}, {"a": lines(l3="own")}, {"a": lines(l15="their")})
    daemon.call("rules", rules=[{"path": "a", "run": shell("sleep 1000"), "seconds": 60}])
    before = look(child)

    def ask() -> None:
        with pytest.raises(OSError):
            daemon.call("rebase", view="child")

    thread = threading.Thread(target=ask)
    thread.start()
    steps = daemon.store / "workspaces/w/steps"
    wait_for(steps / "child/0/0.out")
    daemon.stop(signal.SIGKILL)
    thread.join()
    deadline = time.monotonic() + 5
    while processes_of(NOBODY):
        assert time.monotonic() < deadline
        time.sleep(0.01)
    daemon.start()
    assert not steps.exists() and daemon.leftovers() == []
    assert look(child) == before
    daemon.call("rules", rules=[])
    assert daemon.call("rebase", view="child")["merged"] == ["a"]
    assert (child / "a").read_text() == lines(l3="own", l15="their")


def test_git_settings_of_the_host(daemon: Daemon) -> None:
    """A repository around the store does not matter."""
    child = fork(daemon, {"a": "1\n"}, {"a": "own\n"}, {"a": "their\n"})
    subprocess.run(["git", "init", "-q", daemon.store], check=True)
    subprocess.run(
        ["git", "-C", daemon.store, "config", "merge.conflictStyle", "diff3"], check=True
    )
    conflict = by_path(daemon.call("rebase", view="child"))["a"]
    marked = "<<<<<<< child\nown\n=======\ntheir\n>>>>>>> main@2\n"
    assert (Path(conflict["folder"]) / "merged").read_text() == marked
    assert (child / "a").read_text() == "own\n"
