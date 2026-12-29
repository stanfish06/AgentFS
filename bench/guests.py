"""Launch Kata and Firecracker inside the disposable vm-clients machine."""

import json
import os
import re
import subprocess
import time
from collections.abc import Callable
from contextlib import ExitStack
from pathlib import Path

from guest import PORT, UID
from tests.daemon import Daemon

BIN = Path("/repo/zig-out/bin")
JOB = Path("/job")
RUN = Path("/run/agentfs-guests")
DISK = Path("/xfs")
HOST = RUN / "host"
FILES = RUN / "user/files.sock"
CONTAINERD = RUN / "containerd.sock"
HYBRID = RUN / "fc.sock"


class Guests(ExitStack):
    def __init__(self) -> None:
        super().__init__()
        self.children: dict[str, subprocess.Popen[bytes]] = {}

    def spawn(self, name: str, *command: Path | str) -> subprocess.Popen[bytes]:
        print(f"starting {name}")
        with (JOB / f"{name}.log").open("ab") as log:
            process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        self.children[name] = process
        self.callback(self.stop, name)
        return process

    def stop(self, name: str) -> None:
        child = self.children.pop(name, None)
        if child is None or child.poll() is not None:
            return
        child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait(timeout=5)

    def wait(self, description: str, condition: Callable[[], object], timeout: int = 90) -> None:
        print(f"waiting for {description}")
        end = time.monotonic() + timeout
        while not condition():
            for name, child in self.children.items():
                if child.poll() is not None:
                    raise RuntimeError(f"{name} exited {child.returncode} before {description}")
            if time.monotonic() > end:
                raise TimeoutError(description)
            time.sleep(0.05)

    def kata(self) -> int:
        config = RUN / "configuration.toml"
        text = Path(os.environ["KATA_CONFIG"]).read_text()
        config.write_text(text.replace('virtio_fs_cache = "auto"', 'virtio_fs_cache = "never"'))
        os.environ["KATA_CONF_FILE"] = str(config)
        self.spawn(
            "containerd",
            "containerd",
            "--address",
            CONTAINERD,
            "--root",
            DISK / "containerd",
            "--state",
            RUN / "state",
        )
        self.wait("containerd", CONTAINERD.is_socket)
        self.spawn(
            "kata",
            "ctr",
            "--address",
            CONTAINERD,
            "run",
            "--rm",
            "--runtime",
            "io.containerd.kata.v2",
            "--net-host",
            "--rootfs",
            "--cap-add",
            "CAP_SYS_ADMIN",
            "--cap-add",
            "CAP_MKNOD",
            "--mount",
            f"type=bind,src={RUN / 'baseline'},dst=/baseline,options=rbind:rw",
            DISK / "guest-root",
            "agentfs-kata",
            "/init",
            "kata",
        )
        # Read the CID allocated to the sole inner QEMU in this private machine.
        cids: set[int] = set()

        def discover() -> bool:
            for path in Path("/proc").glob("[0-9]*/cmdline"):
                try:
                    args = path.read_bytes()
                except (FileNotFoundError, ProcessLookupError):
                    continue
                if b"qemu-system" in args.split(b"\0", 1)[0]:
                    cids.update(int(v) for v in re.findall(rb"guest-cid=(\d+)", args))
            return bool(cids)

        self.wait("Kata guest CID", discover)
        (cid,) = cids
        print(f"Kata CID {cid}")
        return cid

    def firecracker(self) -> None:
        config = RUN / "fc.json"
        args = "console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda ro init=/init"
        config.write_text(
            json.dumps(
                {
                    "boot-source": {
                        "kernel_image_path": os.environ["KATA_ASSETS"] + "/vmlinux.container",
                        "boot_args": args,
                    },
                    "machine-config": {"vcpu_count": 2, "mem_size_mib": 1024},
                    "drives": [
                        {
                            "drive_id": "root",
                            "path_on_host": str(DISK / "guest.ext4"),
                            "is_root_device": True,
                            "is_read_only": True,
                        }
                    ],
                    "vsock": {"guest_cid": 42, "uds_path": str(HYBRID)},
                }
            )
        )
        self.spawn("firecracker", "firecracker", "--no-api", "--config-file", config)

    def api(self, view: Path) -> None:
        # The application process can reach just the selected directory.
        folder = RUN / "app"
        folder.mkdir()
        subprocess.run(["mount", "--bind", view, folder], check=True)
        self.callback(subprocess.run, ["umount", folder], check=True)
        self.spawn(
            "api",
            "runuser",
            "-u",
            "dev",
            "--",
            BIN / "agentfs-files",
            "serve",
            "--root",
            folder,
            "--socket",
            FILES,
        )
        self.wait("application socket", FILES.is_socket)

    def mount(self, view: Path, cid: int) -> None:
        endpoint = RUN / "view.sock"
        self.spawn(
            "broker",
            BIN / "viewfs",
            "serve",
            view,
            f"unix:{endpoint}",
            f"unix:{HYBRID}_{PORT}",
            f"vsock:{cid}:{PORT}",
        )
        self.wait("file broker", endpoint.is_socket)
        self.spawn("host", BIN / "viewfs", "mount", HOST, f"unix:{endpoint}")
        self.wait("host mount", HOST.is_mount)


def files(*args: str, data: bytes | None = None) -> bytes:
    return subprocess.run(
        [BIN / "agentfs-files", "--socket", FILES, *args],
        input=data,
        capture_output=True,
        check=True,
        timeout=10,
    ).stdout


def main() -> None:
    assert Path("/job/command").is_file() and Path("/dev/kvm").is_char_device()
    RUN.mkdir()
    HOST.mkdir()
    for directory in (RUN / "user", RUN / "baseline"):
        directory.mkdir(mode=0o700)
        os.chown(directory, UID, UID)
    base = Path(os.environ["AGENTFS_VOLUME"]) / "test-guests"
    base.mkdir()
    daemon = Daemon(base)
    with Guests() as clients:
        clients.callback(daemon.stop)
        daemon.start()
        daemon.call("create", uid=UID, gid=UID, build=["target"])
        view = daemon.view()
        clients.api(view)
        files("create", "input", data=b"before boot")
        assert files("read", "input") == b"before boot"
        print("API visible before guest boot")
        cid = clients.kata()
        clients.mount(view, cid)
        clients.firecracker()
        for name in ("kata", "firecracker"):
            clients.wait(f"{name} mount", (HOST / f"{name}.ready").exists)
        assert files("read", "firecracker.ready") == b"ready"
        (HOST / "finish").touch()
        for name in ("kata", "firecracker"):
            assert clients.children[name].wait(timeout=30) == 0, name
        assert files("read", "kata.ready") == b"ready"
        print("Guest and host mounts passed")


if __name__ == "__main__":
    try:
        main()
    except BaseException:
        for name in ("api", "containerd", "kata", "broker", "host", "firecracker"):
            log = JOB / f"{name}.log"
            if log.is_file():
                print(f"{name} tail\n" + log.read_bytes()[-2000:].decode(errors="replace"))
        raise
