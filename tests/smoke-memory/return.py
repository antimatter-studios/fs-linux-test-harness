"""Measure the shared RAM backing only the pages this smoke workload touched."""

import ctypes
import errno
import fcntl
import json
import mmap
import os
import shlex
import signal
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

MIB = 1024 * 1024
WORKLOAD = 256 * MIB
MIN_GROWTH = 16 * MIB
MIN_RETURN = 2 * MIB
REPORT_TIMEOUT = 90
BASELINE_TIMEOUT = 90
CALL_TIMEOUT = 120
RESIDENCY_QUIET = 4
RAM_NAME = "/memfd:memory-backend-memfd (deleted)"
DRIVER = Path("/sys/bus/virtio/drivers/virtio_balloon")
DEVICES = Path("/sys/bus/virtio/devices")
TIMING_LOCK = Path("/run/flth-balloon-timing.lock")
REPORTING_ORDER = Path("/sys/module/page_reporting/parameters/page_reporting_order")
BOOT_ID = "/proc/sys/kernel/random/boot_id"


def wait_for(predicate, seconds, failure):
    end = time.monotonic() + seconds
    while not predicate():
        if time.monotonic() >= end:
            raise TimeoutError(failure)
        time.sleep(0.25)


def guest_memory(marker):
    size = mmap.PAGESIZE
    memory = mmap.mmap(-1, WORKLOAD, flags=mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
    memory.madvise(mmap.MADV_HUGEPAGE)
    started = time.monotonic()
    for i in range(0, WORKLOAD, size):
        memory[i : i + len(marker)] = marker
    return memory, (time.monotonic() - started) * 1000


def guest_physical_pages(memory):
    start = ctypes.addressof(ctypes.c_char.from_buffer(memory))
    with open("/proc/self/pagemap", "rb", buffering=0) as table:
        table.seek(start // mmap.PAGESIZE * 8)
        entries = list(
            struct.iter_unpack("=Q", table.read(WORKLOAD // mmap.PAGESIZE * 8))
        )
    frames = [entry & ((1 << 55) - 1) for (entry,) in entries if entry >> 63]
    if len(frames) != WORKLOAD // mmap.PAGESIZE or not all(frames):
        raise RuntimeError("guest pagemap did not expose every resident PFN")
    # These are the harness's q35 and virt machines. The q35 smoke guest
    # fits below the PCI hole. The virt machine places RAM at 1 GiB.
    base = {"x86_64": 0, "aarch64": 0x40000000}[os.uname().machine]
    return [frame * mmap.PAGESIZE - base for frame in frames]


def guest(directory, mode):
    marker = os.urandom(16)
    memory, touch_ms = guest_memory(marker)
    if mode == "on":
        offsets = guest_physical_pages(memory)
        info = directory / "pages.tmp"
        info.write_text(json.dumps({"offsets": offsets, "marker": marker.hex()}))
        info.rename(directory / "pages.json")
        wait_for(
            (directory / "release").exists,
            CALL_TIMEOUT,
            "host did not acknowledge the held pages",
        )
    started = time.monotonic()
    memory.close()
    print(
        f"  reporting {mode}: touch {touch_ms:.1f} ms, release {(time.monotonic() - started) * 1000:.1f} ms",
        flush=True,
    )


def balloon_name():
    # The device is still visible here when its driver is unbound.
    devices = [
        device.name
        for device in DEVICES.glob("virtio[0-9]*")
        if (device / "device").read_text().strip() == "0x0005"
    ]
    if len(devices) != 1:
        raise RuntimeError("expected one virtio balloon device")
    return devices[0]


def rebind_balloon(name):
    bound = DRIVER / name

    def ensure_bound():
        if bound.exists():
            return True
        try:
            (DRIVER / "bind").write_text(name)
        except OSError as error:
            if error.errno not in (errno.EBUSY, errno.EEXIST, errno.ENODEV):
                raise
        return bound.exists()

    wait_for(ensure_bound, CALL_TIMEOUT, f"balloon {name} did not rebind")


def guest_terminate(_signum, _frame):
    raise InterruptedError("guest balloon timing interrupted by SIGTERM")


def guest_timing_off(token):
    previous = signal.signal(signal.SIGTERM, guest_terminate)
    try:
        with TIMING_LOCK.open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            lock.seek(0)
            # Host recovery records the token before rebind. A delayed
            # timing call then leaves the recovered device bound.
            if token in lock.read().splitlines():
                return
            name = balloon_name()
            try:
                (DRIVER / "unbind").write_text(name)
                guest(None, "off")
            finally:
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                rebind_balloon(name)
    finally:
        signal.signal(signal.SIGTERM, previous)


def guest_restore(token):
    # Wait out any timing call still unwinding after the host timed out.
    with TIMING_LOCK.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        lock.write(f"{token}\n")
        lock.flush()
        rebind_balloon(balloon_name())


def residency(mapping):
    # mincore inspects the memfd's resident pages without faulting them in.
    address = ctypes.addressof(ctypes.c_char.from_buffer(mapping))
    flags = (ctypes.c_ubyte * (len(mapping) // mmap.PAGESIZE))()
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.mincore(ctypes.c_void_p(address), ctypes.c_size_t(len(mapping)), flags):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))
    return flags


def data_at(fd, offset):
    # A page can lose RSS while retaining backing in swap. SEEK_DATA tests
    # for the backing itself, independently of residency.
    try:
        return os.lseek(fd, offset, os.SEEK_DATA) == offset
    except OSError as error:
        if error.errno != errno.ENXIO:
            raise
        return False


def measure_return(vm, fd, mapping, share, run_guest):
    with tempfile.TemporaryDirectory(prefix="flth-balloon-", dir=share) as temp:
        directory = Path(temp)
        before = residency(mapping)
        worker = subprocess.Popen(
            [vm, "run", run_guest("on", f"/share/{directory.name}")]
        )
        try:
            manifest = directory / "pages.json"
            wait_for(
                lambda: manifest.exists() or worker.poll() is not None,
                CALL_TIMEOUT,
                "guest did not publish its resident pages",
            )
            if not manifest.exists():
                raise RuntimeError(
                    f"guest exited before publishing its pages (status {worker.poll()})"
                )
            info = json.loads(manifest.read_text())
            marker = bytes.fromhex(info["marker"])
            offsets = info["offsets"]
            if any(not 0 <= offset <= len(mapping) - len(marker) for offset in offsets):
                raise RuntimeError(
                    "guest physical address lies outside the shared memfd"
                )
            held = residency(mapping)
            pages = {offset // mmap.PAGESIZE for offset in offsets}
            grown = {page for page in pages if not before[page] & 1 and held[page] & 1}
            # Verify the guest address translation against bytes in the memfd
            # while the workload owns them. Check residency before reading.
            if any(os.pread(fd, len(marker), offset) != marker for offset in offsets):
                raise RuntimeError("guest page markers do not match the QEMU memfd")
        finally:
            (directory / "release").touch()
            try:
                status = worker.wait(timeout=CALL_TIMEOUT)
            except subprocess.TimeoutExpired:
                worker.kill()
                worker.wait()
                raise
            if status:
                raise RuntimeError(f"guest memory workload exited with status {status}")

        print(
            f"  workload grew resident RAM by {len(grown) * mmap.PAGESIZE // 1024} KiB",
            flush=True,
        )
        if len(grown) * mmap.PAGESIZE < MIN_GROWTH:
            return False

        pending = {page * mmap.PAGESIZE for page in grown}
        started = time.monotonic()
        returned = 0
        while True:
            current = residency(mapping)
            pending = {
                offset
                for offset in pending
                if current[offset // mmap.PAGESIZE] & 1 or data_at(fd, offset)
            }
            released = (len(grown) - len(pending)) * mmap.PAGESIZE
            if released != returned:
                print(
                    f"  reporting progress: {released // 1024} KiB of workload backing released",
                    flush=True,
                )
                returned = released
            if returned >= MIN_RETURN:
                return True
            if time.monotonic() - started >= REPORT_TIMEOUT:
                raise TimeoutError(
                    f"reporting stalled below {MIN_RETURN // 1024} KiB after {REPORT_TIMEOUT}s "
                    f"(released {returned // 1024} KiB of {len(grown) * mmap.PAGESIZE // 1024} KiB "
                    "newly resident workload RAM)"
                )
            time.sleep(1)


def wait_for_resident_plateau(mapping, deadline):
    previous = sum(page & 1 for page in residency(mapping))
    quiet_since = time.monotonic()
    while True:
        now = time.monotonic()
        remaining = min(deadline - now, RESIDENCY_QUIET - (now - quiet_since))
        if remaining <= 0:
            return
        time.sleep(min(1, remaining))
        current = sum(page & 1 for page in residency(mapping))
        if current < previous:
            quiet_since = time.monotonic()
        previous = current


def establish_baseline(vm, fd, mapping, share, run_guest):
    # Release setup's clean cache once. A warm probe also leaves its pages
    # free for reporting. Wait for the resident count to settle before retrying.
    subprocess.run(
        [vm, "run", "echo 1 > /proc/sys/vm/drop_caches"],
        check=True,
        timeout=CALL_TIMEOUT,
    )
    deadline = time.monotonic() + BASELINE_TIMEOUT
    while True:
        wait_for_resident_plateau(mapping, deadline)
        if measure_return(vm, fd, mapping, share, run_guest):
            return
        if time.monotonic() >= deadline:
            raise TimeoutError(
                f"workload never grew resident RAM by {MIN_GROWTH // 1024} KiB "
                f"within the {BASELINE_TIMEOUT}s baseline retry window"
            )


def measure_timings(vm, run_guest, same_boot):
    # Timing is informational. Restore the driver even if the guest was
    # killed before it could finish its own cleanup.
    token = os.urandom(8).hex()
    try:
        timing = subprocess.run(
            [vm, "exec", f"{same_boot}; {run_guest('off', token)}"],
            check=False,
            timeout=CALL_TIMEOUT,
        )
        if timing.returncode:
            print(
                f"  reporting off: timing unavailable (guest status {timing.returncode})",
                flush=True,
            )
    except subprocess.TimeoutExpired:
        print("  reporting off: timing unavailable (guest call timed out)", flush=True)
    finally:
        subprocess.run(
            [vm, "exec", f"{same_boot}; {run_guest('restore', token)}"],
            check=True,
            timeout=CALL_TIMEOUT,
        )


def timing_boot_guard(vm):
    boot_id = subprocess.check_output(
        [vm, "exec", f"cat {BOOT_ID}"], text=True, timeout=CALL_TIMEOUT
    ).strip()
    if not boot_id:
        raise RuntimeError("guest returned an empty boot ID")
    expected = shlex.quote(boot_id)
    return (
        f"current_boot=$(cat {BOOT_ID}) || exit 1; "
        f'if [ "$current_boot" != {expected} ]; then '
        'printf "smoke memory: guest rebooted during balloon timing (boot ID %s -> %s)\\n" '
        f'{expected} "$current_boot" >&2; exit 1; fi'
    )


def host(vm, pid, share, repo):
    source = shlex.quote(Path(__file__).read_text())

    def run_guest(mode, argument):
        return f"python3 -u -c {source} {mode} {shlex.quote(argument)}"

    # The Debian cloud box keeps /boot/config-$(uname -r). The Pi image's build
    # removes it after mkinitramfs and its kernel has no CONFIG_IKCONFIG_PROC, so
    # there ask the live kernel: page_reporting's parameter proves it is built in,
    # and the bound virtio_balloon module and feature bit below prove the driver.
    guest_check = (
        "set -e; "
        "config=/boot/config-$(uname -r); "
        'if [ -r "$config" ]; then '
        'grep -x CONFIG_PAGE_REPORTING=y "$config"; '
        "grep -Ex 'CONFIG_VIRTIO_BALLOON=[my]' \"$config\"; "
        "else "
        "test -r /sys/module/page_reporting/parameters/page_reporting_order; "
        "test -d /sys/module/virtio_balloon; "
        "fi; "
        f'test "$(findmnt -n -o FSTYPE {shlex.quote(repo)})" = virtiofs; '
        # features prints bit 0 first; VIRTIO_BALLOON_F_REPORTING is bit 5.
        f"grep '^.....1' {DRIVER}/virtio[0-9]*/features"
    )
    subprocess.run([vm, "run", guest_check], check=True, timeout=CALL_TIMEOUT)
    for ram in (Path("/proc") / pid / "fd").iterdir():
        try:
            if os.readlink(ram) == RAM_NAME:
                break
        except FileNotFoundError:
            continue  # QEMU can close unrelated descriptors during inspection.
    else:
        raise RuntimeError("could not find QEMU's shared RAM memfd")

    with (
        ram.open("rb") as backing,
        mmap.mmap(backing.fileno(), 0, access=mmap.ACCESS_COPY) as mapping,
    ):
        establish_baseline(vm, backing.fileno(), mapping, share, run_guest)

    same_boot = timing_boot_guard(vm)
    measure_timings(vm, run_guest, same_boot)
    read_share = f"cat {shlex.quote(repo + '/setup.sh')} >/dev/null"
    subprocess.run(
        [vm, "exec", f"{same_boot}; {guest_check}; {read_share}"],
        check=True,
        timeout=CALL_TIMEOUT,
    )


if __name__ == "__main__":
    try:
        if sys.argv[1] == "on":
            guest(Path(sys.argv[2]), "on")
        elif sys.argv[1] == "off":
            guest_timing_off(sys.argv[2])
        elif sys.argv[1] == "restore":
            guest_restore(sys.argv[2])
        else:
            vm, pid, share, repo = sys.argv[1:]
            try:
                host(vm, pid, Path(share), repo)
            except TimeoutError:
                try:
                    subprocess.run(
                        [
                            vm,
                            "exec",
                            f"cat {REPORTING_ORDER} /proc/buddyinfo; grep '^MemFree:' /proc/meminfo",
                        ],
                        check=False,
                        timeout=15,
                    )
                except subprocess.TimeoutExpired:
                    print("  guest reporting diagnostics timed out", file=sys.stderr)
                raise
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"smoke memory: {error}")
