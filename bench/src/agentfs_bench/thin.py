"""Disposable dm-thin pool for the XFS block snapshot comparison in the test VM."""

import secrets
import shutil
import subprocess
import threading
from contextlib import ExitStack
from itertools import count
from pathlib import Path

# A 1 GiB thin device holds the 100,000-file fixture. Device-mapper sizes use 512 B sectors.
SECTORS_PER_MIB = 2048
DEVICE_MIB = 1024
POOL_MIB = 4096
METADATA_MIB = 64
CHUNK_SECTORS = 128
TEST_DISK = Path("/dev/disk/by-id/virtio-agentfs-xfs")


def command(*args: str | Path) -> str:
    return subprocess.check_output(args, text=True, timeout=90).strip()


class ThinPool:
    """Allocate only devices backed by new files on the VM's dedicated scratch disk."""

    def __init__(self, folder: Path) -> None:
        self.folder = folder
        self.name = f"agentfs-{secrets.token_hex(8)}"
        self.cleanup = ExitStack()
        self._ids = count(1)
        self._active: dict[int, threading.Lock] = {}

    def _loop(self, filename: str, mib: int) -> str:
        image = self.folder / filename
        with image.open("xb") as stream:
            stream.truncate(mib << 20)
        device = command("losetup", "--find", "--show", image)
        self.cleanup.callback(command, "losetup", "--detach", device)
        return device

    def _create(self, name: str, table: str) -> Path:
        command("dmsetup", "create", name, "--addnodeoncreate", "--table", table)
        self.cleanup.callback(command, "dmsetup", "remove", "--retry", name)
        node = Path("/dev/mapper") / name
        if not node.is_block_device():
            raise RuntimeError(f"device-mapper did not create {node}")
        return node

    def initialize(self) -> None:
        if not TEST_DISK.is_block_device() or self.folder.stat().st_dev != TEST_DISK.stat().st_rdev:
            raise RuntimeError("dm-thin requires the dedicated XFS disk in the AgentFS test VM")
        if shutil.disk_usage(self.folder).free < (POOL_MIB + METADATA_MIB) << 20:
            raise RuntimeError("insufficient space for the comparison pool")
        metadata = self._loop("metadata", METADATA_MIB)
        data = self._loop("data", POOL_MIB)
        sectors = POOL_MIB * SECTORS_PER_MIB
        self.device = self._create(
            self.name,
            f"0 {sectors} thin-pool {metadata} {data} {CHUNK_SECTORS} 0 1 error_if_no_space",
        )
        command("dmsetup", "message", self.name, "0", "create_thin 0")

    def mount(self, number: int, folder: Path) -> None:
        device = self._create(
            f"{self.name}-{number}",
            f"0 {DEVICE_MIB * SECTORS_PER_MIB} thin {self.device} {number}",
        )
        if number == 0:
            # Format only the new pool's first logical device. Snapshots share its UUID.
            command("mkfs.xfs", "-q", "-K", device)
        folder.mkdir()
        command("mount", "-t", "xfs", "-o", "nouuid,noatime", device, folder)
        self.cleanup.callback(command, "umount", folder)
        self._active[number] = threading.Lock()

    def snapshot(self, origin: int) -> int:
        number = next(self._ids)
        create = ("dmsetup", "message", self.name, "0", f"create_snap {number} {origin}")
        if origin in self._active:
            # The kernel requires suspending an active origin. Serialize only callers
            # snapshotting that origin and always resume it, even on pool exhaustion.
            with self._active[origin]:
                device = f"{self.name}-{origin}"
                command("dmsetup", "suspend", device)
                try:
                    command(*create)
                finally:
                    command("dmsetup", "resume", device)
        else:
            command(*create)
        return number
