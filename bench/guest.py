"""Run as the trusted mount helper in the isolated Kata and Firecracker test images."""

import ctypes
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path("/workspace")
PORT = 4520
UID = 1000


def connect() -> subprocess.Popen[bytes]:
    # The broker authorizes the actual CID assigned by Kata after QEMU starts.
    deadline = time.monotonic() + 45
    while time.monotonic() < deadline:
        relay = subprocess.Popen(["/bin/viewfs", "mount", str(ROOT), f"vsock:2:{PORT}"])
        while relay.poll() is None:
            if ROOT.is_mount():
                return relay
            if time.monotonic() >= deadline:
                relay.kill()
                relay.wait()
                break
            time.sleep(0.05)
        time.sleep(0.25)
    raise TimeoutError("guest FUSE mount")


def guest(name: str) -> None:
    print(f"guest {name} boot {Path('/proc/sys/kernel/random/boot_id').read_text().strip()}")
    relay = connect()
    try:
        # Only the trusted helper mounts the view. Run project tools as the agent.
        subprocess.run(
            [sys.executable, "-u", __file__, "probe", name],
            cwd=ROOT,
            user=UID,
            group=UID,
            extra_groups=[],
            check=True,
            timeout=180,
        )
    finally:
        relay.terminate()
        relay.wait(timeout=5)
    print(f"guest {name} completed")


def probe(name: str) -> None:
    assert os.geteuid() == UID
    assert (ROOT / "input").read_bytes() == b"before boot"
    (ROOT / f"{name}.ready").write_text("ready")
    deadline = time.monotonic() + 90
    while not (ROOT / "finish").exists():
        if time.monotonic() >= deadline:
            raise TimeoutError("no finish signal")
        time.sleep(0.05)


if __name__ == "__main__":
    if sys.argv[1] == "probe":
        probe(sys.argv[2])
    else:
        guest(sys.argv[1])
        if os.getpid() == 1:
            os.sync()
            ctypes.CDLL(None).reboot(0x01234567)  # LINUX_REBOOT_CMD_RESTART
