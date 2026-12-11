#!/usr/bin/env python3
"""Inspect a sealed guest disk without mounting or booting it.

usage: zfs-vm-disk-inspect.py RAW_DISK BUILDER_MACHINE_ID KEY_BLOB... --outside-sha256 SHA256
       zfs-vm-disk-inspect.py --seal RAW_DISK --fresh-sha256 SHA256

debugfs reads the root filesystem read-only. Every stored byte of the disk is
also searched for private keys, the builder's keys and common token forms, so
a deleted file whose blocks survived is found too. Any finding exits 1.
Sealing discards free ext4 blocks and retired journal transactions offline.
"""

import argparse
from email.parser import Parser
import errno
import hashlib
import json
import os
from pathlib import Path
import posixpath
import re
import select
import struct
import subprocess
import sys
import time

seal = len(sys.argv) > 1 and sys.argv[1] == "--seal"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--architecture", choices=("amd64", "arm64"), default="amd64")
if seal:
    parser.add_argument("--seal", dest="raw", required=True)
    parser.add_argument("--fresh-sha256", required=True)
    args = parser.parse_args()
    raw = args.raw
else:
    parser.add_argument("raw")
    parser.add_argument("machine_id")
    parser.add_argument("blobs", nargs="+")
    parser.add_argument("--known-hosts")
    parser.add_argument("--outside-sha256", required=True)
    parser.add_argument("--sealed-sha256", required=True)
    parser.add_argument("--metadata-dir")
    parser.add_argument("--kernel-release")
    args = parser.parse_args()
    raw, machine_id, blobs = args.raw, args.machine_id, args.blobs
    if args.known_hosts:
        host_keys = []
        with open(args.known_hosts, encoding="ascii") as known_hosts:
            for line in known_hosts:
                fields = line.split()
                if fields and not fields[0].startswith("#"):
                    if len(fields) != 3 or fields[0].startswith("@"):
                        sys.exit("inspect: malformed builder known-hosts entry")
                    host_keys.append(fields[2])
        if not host_keys:
            sys.exit("inspect: no builder host keys")
        blobs.extend(host_keys)
    if (
        not re.fullmatch(r"[0-9a-f]{32}", machine_id)
        or not blobs
        or not all(len(b) > 40 for b in blobs)
    ):
        sys.exit("inspect: the builder's machine-id and key blobs are required")


def tool(*command, timeout=15):
    try:
        return subprocess.run(command, capture_output=True, check=True, timeout=timeout)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        sys.exit(f"inspect: {command[0]} failed: {error.__class__.__name__}")


disk_size = os.stat(raw).st_size
table = json.loads(tool("sfdisk", "--json", raw).stdout)["partitiontable"]
sector_size = 512
sectors = disk_size // sector_size
root_start = 262144
root_sectors = (sectors - 33 - root_start) // 8 * 8
root_types = {
    "amd64": "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709",
    "arm64": "B921B045-1DF0-41C3-AF44-4C6F280D3FAE",
}
layout = [(1, root_start, root_sectors, root_types[args.architecture])]
if args.architecture == "amd64":
    layout.append((14, 2048, 6144, "21686148-6449-6E6F-744E-656564454649"))
layout.append((15, 8192, 253952, "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"))
part_prefix = table["device"] + ("p" if table["device"][-1].isdigit() else "")
expected = [(f"{part_prefix}{n}", start, size, kind) for n, start, size, kind in layout]
actual = [
    (p["node"], p["start"], p["size"], p["type"].upper()) for p in table["partitions"]
]
if (
    table["label"] != "gpt"
    or table["sectorsize"] != sector_size
    or table["firstlba"] != 2048
    or table["lastlba"] != sectors - 34
    or disk_size % sector_size
    or root_sectors <= 0
    or actual != expected
):
    sys.exit("inspect: unexpected partition layout")
tool("sfdisk", "--verify", raw)
offset = root_start * sector_size
root_bytes = root_sectors * sector_size
source = f"{raw}?offset={offset}"
bad = 0


def outside_digest():
    root_end = offset + root_bytes
    backup = disk_size - 33 * sector_size
    digest = hashlib.sha256()
    with open(raw, "rb") as disk:
        for start, end in ((34 * sector_size, 2048 * sector_size), (root_end, backup)):
            disk.seek(start)
            if disk.read(end - start) != bytes(end - start):
                sys.exit("inspect: nonzero data in an unpartitioned gap")
        for start, end in ((0, offset), (root_end, disk_size)):
            disk.seek(start)
            for count in range(start, end, 1 << 20):
                size = min(end - count, 1 << 20)
                data = disk.read(size)
                if len(data) != size:
                    sys.exit("inspect: short read outside ext4")
                digest.update(data)
    return digest.hexdigest()


def report(good, what):
    global bad
    bad += not good
    print(f"scrub {'ok  ' if good else 'FAIL'} {what}")


def debugfs(command):
    done = tool("debugfs", "-R", command, source)
    lines = [
        line
        for line in done.stderr.decode(errors="replace").splitlines()
        if line and not line.startswith("debugfs ")
    ]
    return done.stdout, lines


def read_debugfs(command):
    out, errors = debugfs(command)
    if errors:
        sys.exit(f"inspect: debugfs could not run {command}")
    return out.decode(errors="replace")


def filesystem_stats():
    return dict(
        line.split(":", 1)
        for line in read_debugfs("stats -h").splitlines()
        if ":" in line
    )


def filesystem_clean(stats):
    features = stats["Filesystem features"].split()
    return stats["Filesystem state"].strip() == "clean" and not (
        {"needs_recovery", "orphan_present"} & set(features)
    )


def verify_free_blocks():
    # debugfs reads ext4's free-block bitmap and inspects every free block.
    # A finding prints a header and then the original bytes. Stop at the
    # first byte after the version banner and never forward its output.
    with subprocess.Popen(
        ["debugfs", "-R", "dump_unused", source],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    ) as reader:
        deadline = time.monotonic() + 180
        output = b""
        try:
            while True:
                if not select.select(
                    [reader.stdout], [], [], max(0, deadline - time.monotonic())
                )[0]:
                    sys.exit("seal: timed out reading ext4 free blocks")
                data = os.read(reader.stdout.fileno(), 256)
                if not data:
                    break
                output += data
                if (
                    len(output) > 256
                    or b"\n" in output.rstrip(b"\n")
                    or output.count(b"\n") > 1
                ):
                    sys.exit(
                        "seal: free ext4 blocks contain nonzero data or could not be read"
                    )
            if not re.fullmatch(rb"debugfs [^\n]+\n", output) or reader.wait(timeout=1):
                sys.exit("seal: could not read ext4 free blocks")
        finally:
            if reader.poll() is None:
                reader.kill()


def verify_zero_range(disk, start, length):
    disk.seek(start)
    while length:
        count = min(length, 1 << 20)
        if disk.read(count) != bytes(count):
            sys.exit(
                "seal: ext4 journal data blocks contain nonzero data or could not be read"
            )
        length -= count


def raw_digest():
    with open(raw, "rb") as disk:
        return hashlib.file_digest(disk, "sha256").hexdigest()


def seal_root():
    stats = filesystem_stats()
    bs = int(stats["Block size"])
    blocks = int(stats["Block count"])
    if (
        not filesystem_clean(stats)
        or bs != 4096
        or offset % bs
        or blocks * bs != root_bytes
        or offset + root_bytes > os.stat(raw).st_size
    ):
        sys.exit("seal: expected a clean, 4 KiB aligned ext4 root partition")
    inode = int(stats["Journal inode"])
    if inode <= 0:
        sys.exit("seal: expected an internal ext4 journal")
    rows = read_debugfs(f"dump_extents -l <{inode}>").splitlines()
    extents = []
    next_logical = 0
    for row in rows[1:]:
        match = re.fullmatch(
            r"\s*\d+/\s*\d+\s+\d+/\s*\d+\s+(\d+)\s*-\s*(\d+)"
            r"\s+(\d+)\s*-\s*(\d+)\s+(\d+)\s*",
            row,
        )
        if not match:
            sys.exit("seal: unexpected journal extent")
        logical, logical_end, physical, physical_end, count = map(int, match.groups())
        if (
            logical != next_logical
            or logical_end + 1 != logical + count
            or physical_end + 1 != physical + count
            or not 0 < physical <= physical_end < blocks
        ):
            sys.exit("seal: invalid journal extent")
        extents.append((logical, physical, count))
        next_logical += count
    if not extents:
        sys.exit("seal: no journal extents found")

    # Keep the JBD2 superblock. With s_start == 0 and s_first == 1, every
    # remaining block is an obsolete journal transaction.
    with open(raw, "rb") as disk:
        disk.seek(offset + extents[0][1] * bs)
        magic, kind, _, size, length, first, _, start = struct.unpack(
            ">8I", disk.read(32)
        )
    if (
        magic != 0xC03B3998
        or kind not in (3, 4)
        or size != bs
        or length != next_logical
        or first != 1
        or length <= first
        or start != 0
    ):
        sys.exit("seal: expected a clean JBD2 journal")

    # On a regular file e2fsck punches holes in free blocks and unused inode
    # table blocks. Do this after unmount to catch frees made during shutdown.
    tool("e2fsck", "-fp", "-E", "discard", source, timeout=180)
    retired = []
    for logical, physical, count in extents:
        keep = min(count, max(0, first - logical))
        if count > keep:
            start_byte = offset + (physical + keep) * bs
            length_bytes = (count - keep) * bs
            retired.append((start_byte, length_bytes))
            tool(
                "fallocate",
                "--punch-hole",
                "--keep-size",
                "--offset",
                str(start_byte),
                "--length",
                str(length_bytes),
                raw,
            )
    verify_free_blocks()
    with open(raw, "rb") as disk:
        for start_byte, length_bytes in retired:
            verify_zero_range(disk, start_byte, length_bytes)
    print("seal verified that all free blocks and retired journal blocks read as zero")
    print(f"seal journal_discard_bytes={(length - first) * bs} zero_fill_bytes=0")


if seal:
    if raw_digest() != args.fresh_sha256:
        sys.exit("seal: fresh disk digest differs from the exported disk")
    outside = outside_digest()
    seal_root()
    if outside != outside_digest():
        sys.exit("seal: bytes outside ext4 changed")
    print(f"seal outside_sha256={outside}")
    print(f"seal sealed_sha256={raw_digest()}")
    sys.exit(0)

if outside_digest() != args.outside_sha256:
    sys.exit("inspect: bytes outside ext4 differ from the fresh disk")
if raw_digest() != args.sealed_sha256:
    sys.exit("inspect: sealed disk digest changed")
report(True, "the expected partition layout and all bytes outside ext4 are verified")


def entries(path):
    """(mode, name, size) of a directory, or None when it does not exist."""
    out, errors = debugfs(f'ls -p "{path}"')
    if errors:
        if not out and [e.strip() for e in errors] == [
            f"{path}: File not found by ext2_lookup"
        ]:
            return None
        sys.exit(f"inspect: cannot list {path}")
    found = []
    dots = []
    for line in out.decode(errors="surrogateescape").rstrip("\n").splitlines():
        match = re.fullmatch(r"/([1-9]\d*)/([0-7]{6})/\d+/\d+/([^/]+)/([0-9]*)/", line)
        if not match:
            sys.exit(f"inspect: invalid directory records for {path}")
        _, mode, name, size = match.groups()
        if name in (".", ".."):
            if int(mode, 8) & 0o170000 != 0o040000:
                sys.exit(f"inspect: invalid directory records for {path}")
            dots.append(name)
        else:
            found.append((int(mode, 8), name, int(size or 0)))
    if dots != [".", ".."]:
        sys.exit(f"inspect: invalid directory records for {path}")
    return found


def walk(path):
    for mode, name, size in entries(path) or []:
        full = f"{path.rstrip('/')}/{name}"
        yield mode, full, size
        if mode & 0o170000 == 0o040000:
            yield from walk(full)


def os_release():
    path = "/etc/os-release"
    stat, errors = debugfs(f'stat "{path}"')
    if not errors and b"Type: symlink" in stat:
        # Debian's base-files installs a relative fast symlink. debugfs cat
        # opens the symlink inode instead of resolving the last component.
        match = re.search(rb'^Fast link dest: "([^"\n]+)"$', stat, re.MULTILINE)
        if not match:
            return b"", ["unreadable os-release link"]
        target = posixpath.normpath(posixpath.join("/etc", os.fsdecode(match[1])))
        if target != "/usr/lib/os-release":
            return b"", ["unexpected os-release link"]
        path = target
    return debugfs(f'cat "{path}"')


# Prove the reader works before absence means anything.
stats = filesystem_stats()
report(filesystem_clean(stats), "the filesystem is clean")
bs = int(stats["Block size"])
if bs != 4096 or int(stats["Block count"]) * bs != root_bytes:
    sys.exit("inspect: ext4 does not fill the expected root partition")
out, errors = os_release()
report(
    not errors and b"VERSION_CODENAME=trixie" in out,
    "the root filesystem is readable and is Debian 13",
)
etc_ssh = entries("/etc/ssh")
report(
    etc_ssh is not None and any(n == "sshd_config" for _, n, _ in etc_ssh),
    "/etc/ssh is readable",
)
report(
    not [n for _, n, _ in etc_ssh or [] if n.startswith("ssh_host_")],
    "no SSH host keys",
)

homes = ["/root"] + [
    f"/home/{n}" for m, n, _ in entries("/home") or [] if m & 0o170000 == 0o040000
]
held = [p for h in homes for _, p, s in walk(f"{h}/.ssh") if s]
report(
    not held,
    f"no authorized keys or other .ssh files in {' '.join(homes)} {held or ''}",
)
history = [p for h in homes for _, p, s in walk(h) if s and p.endswith("_history")]
report(not history, f"no shell history {history or ''}")
tokens = [
    p
    for h in homes
    for _, p, s in walk(h)
    if os.path.basename(p)
    in (".netrc", ".git-credentials", ".npmrc", "credentials", "config.json")
]
report(not tokens, f"no credential files in home directories {tokens or ''}")
report(entries("/root") is not None, "/root is readable")

sizes = {n: s for _, n, s in entries("/etc") or []}
report(
    sizes.get("machine-id") == 0,
    f"/etc/machine-id is empty (size {sizes.get('machine-id')})",
)
report("hostid" not in sizes, "no /etc/hostid")
for path, names in (
    ("/var/lib/dbus", ["machine-id"]),
    ("/var/lib/systemd", ["random-seed", "credential.secret"]),
    ("/var/lib/dkms", ["mok.key", "mok.pub"]),
    ("/etc/cloud/cloud.cfg.d", ["99_vagrant.cfg"]),
):
    here = {n for _, n, _ in entries(path) or []}
    report(not here & set(names), f"{path}: none of {' '.join(names)}")
logs = [p for m, p, s in walk("/var/log") if m & 0o170000 == 0o100000 and s]
report(entries("/var/log") is not None and not logs, f"no log contents {logs or ''}")
dkms_logs = [p for _, p, s in walk("/var/lib/dkms") if s and p.endswith(".log")]
report(not dkms_logs, f"no DKMS log contents {dkms_logs or ''}")
logins = [p for m, p, s in walk("/var/lib/wtmpdb") if m & 0o170000 == 0o100000 and s]
report(not logins, f"no login records {logins or ''}")
report(not entries("/var/lib/cloud/instances"), "no cloud-init instance data")
report(not entries("/var/lib/cloud"), "no cloud-init state")
swap_files = [
    f"{path.rstrip('/')}/{name}"
    for path in ("/", "/boot", "/var", "/var/lib", "/var/swap")
    for mode, name, _ in entries(path) or []
    if mode & 0o170000 != 0o040000
    and re.fullmatch(r"swap|swapfile(?:\.\d+)?|swap\.img|.+\.swap", name)
]
report(not swap_files, f"no swap files {swap_files or ''}")
crash_paths = ("/var/crash", "/var/lib/systemd/coredump", "/var/lib/apport/coredump")
crash_dumps = [path for path in crash_paths if entries(path)]
crash_dumps.extend(
    f"/{name}"
    for mode, name, _ in entries("/") or []
    if mode & 0o170000 != 0o040000
    and re.fullmatch(r"core(?:\.\d+)?|vmcore(?:\..+)?", name)
)
report(not crash_dumps, f"no crash dumps {crash_dumps or ''}")
for path in ("/tmp", "/var/tmp"):
    report(not entries(path), f"{path} is empty {entries(path) or ''}")

patterns = {
    "private key": re.compile(
        rb"-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----\r?\n(?:[A-Za-z0-9+/=]{60,}\r?\n)"
    ),
    "GitHub token": re.compile(
        rb"gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{60}"
    ),
    "AWS key": re.compile(
        rb"(?<![A-Z0-9])AKIA(?!IOSFODNN7EXAMPLE)[A-Z0-9]{16}(?![A-Z0-9])"
    ),
    "swap signature": re.compile(rb"SWAPSPACE2|SWAP-SPACE"),
    "builder key": re.compile(b"|".join(re.escape(b.encode()) for b in blobs)),
    "builder machine-id": re.compile(machine_id.encode()),
}
hits = {}
step, overlap = 16 << 20, 8192
sentinels = {
    512: b"EFI PART",
    offset + 1024 + 56: b"\x53\xef",
    disk_size - 512: b"EFI PART",
}
with open(raw, "rb", buffering=0) as disk:
    fd, pos, scanned, sparse = disk.fileno(), 0, 0, 0
    while pos < disk_size:
        try:
            data_start = os.lseek(fd, pos, os.SEEK_DATA)
        except OSError as error:
            if error.errno != errno.ENXIO:
                raise
            sparse += disk_size - pos
            break
        hole = os.lseek(fd, data_start, os.SEEK_HOLE)
        if not pos <= data_start < hole <= disk_size:
            sys.exit("inspect: invalid sparse extent")
        sparse += data_start - pos
        pos, tail = data_start, b""
        while pos < hole:
            count = min(step, hole - pos)
            data = os.pread(fd, count, pos)
            if len(data) != count:
                sys.exit("inspect: short read scanning disk data")
            block, base = tail + data, pos - len(tail)
            for at, signature in tuple(sentinels.items()):
                start = at - base
                if 0 <= start and block[start : start + len(signature)] == signature:
                    del sentinels[at]
            for name, pattern in patterns.items():
                for m in pattern.finditer(block):
                    position = base + m.start()
                    if name != "swap signature" or (position + 10) % 4096 == 0:
                        hits.setdefault(name, set()).add(position)
            scanned += len(data)
            pos += len(data)
            tail = block[-overlap:]
report(
    not sentinels and scanned + sparse == disk_size,
    f"searched {scanned} stored bytes and accounted for {sparse} sparse bytes",
)


def owners(at):
    if not offset <= at < offset + root_bytes:
        return ["outside the root filesystem"]
    block = (at - offset) // bs
    inode = debugfs(f"icheck {block}")[0].decode().splitlines()[-1].split()[-1]
    if not inode.isdigit():
        return ["no file"]
    paths = re.findall(
        rf"^{inode}\s+(/[^\n]+)$",
        read_debugfs(f"ncheck {inode}"),
        re.MULTILINE,
    )
    return [f"inode {inode} {path}" for path in paths] or [f"inode {inode}"]


# The builder's public keys and machine-id are also useful scrub canaries.
# A private key or token is fatal wherever it lies, except the published
# examples observed in the pinned Debian packages.
def packaged_key_offsets():
    # Debian libgnutls30t64 3.8.9-3+deb13u4, matched against signed
    # Debian Packages entries before extracting the libraries.
    libraries = {
        # Package SHA-256: 18a8bdfd91c7e3bcb01719d55a2b56849c7160b34f1f52b1c4fdfdd41bf1352b
        "amd64": ("x86_64", 2246712, "4b14edde42e7cbeefd8a6d88d035e096f2e6412a535388bb1d073a1c196e2822"),
        # Package SHA-256: 337ef41ab360015d051d6a07f85f8aa6706b35712e3dea23157eba9c902196e2
        "arm64": ("aarch64", 2369280, "560c04722d04d0331b0eeda8a249491139ba46bf0e294897ebceb04993380596"),
    }
    triplet, size, digest = libraries[args.architecture]
    path = f"/usr/lib/{triplet}-linux-gnu/libgnutls.so.30.40.3"
    stat, errors = debugfs(f'stat "{path}"')
    if not stat and [error.strip() for error in errors] == [
        f"{path}: File not found by ext2_lookup"
    ]:
        return set()
    if (
        errors
        or b"Type: regular" not in stat
        or not re.search(rb"\bSize: %d\s*$" % size, stat, re.MULTILINE)
    ):
        report(False, "the GnuTLS library matches the authenticated Debian package")
        return set()
    data, errors = debugfs(f'cat "{path}"')
    verified = not errors and hashlib.sha256(data).hexdigest() == digest
    report(verified, "the GnuTLS library matches the authenticated Debian package")
    if not verified:
        return set()
    allowed = set()
    with open(raw, "rb") as disk:
        for match in patterns["private key"].finditer(data):
            first, last = match.start() // bs, (match.end() - 1) // bs
            blocks = [
                int(read_debugfs(f'bmap "{path}" {logical}'))
                for logical in range(first, last + 1)
            ]
            block = blocks[0]
            at = offset + block * bs + match.start() % bs
            disk.seek(at)
            if (
                block
                and blocks == list(range(block, block + len(blocks)))
                and at + len(match[0]) <= offset + root_bytes
                and disk.read(len(match[0])) == match[0]
            ):
                allowed.add(at)
    return allowed


packaged_offsets = packaged_key_offsets()
for name in patterns:
    locations = hits.get(name, set())
    allowed = locations & packaged_offsets if name == "private key" else set()
    where = sorted({owner for a in locations - allowed for owner in owners(a)})
    if name.startswith("builder"):
        kept = [w for w in where if not re.match(r"no file$|inode [78](?: |$)", w)]
        print(f"scrub note {name}: {len(hits.get(name, ()))} raw leftovers {where}")
        report(not kept, f"no file holds the {name} {kept or ''}")
        report(not where, f"no raw leftovers of the {name}")
    else:
        if allowed:
            print(
                f"scrub note verified {len(allowed)} private-key examples in the pinned GnuTLS library"
            )
        report(not where, f"no {name} anywhere on the disk {where or ''}")


def export_metadata(destination, release):
    if not release or not re.fullmatch(r"[0-9][A-Za-z0-9.+~-]*", release):
        sys.exit("inspect: invalid metadata kernel release")
    root = Path(destination)
    status = read_debugfs('cat "/var/lib/dpkg/status"')
    packages = {}
    for paragraph in status.split("\n\n"):
        fields = Parser().parsestr(paragraph, headersonly=True)
        state = str(fields.get("Status", "")).split()
        if state[-1:] != ["installed"]:
            continue
        if len(state) != 3 or state[1] != "ok":
            sys.exit("inspect: inconsistent installed package state")
        name, arch, version = (
            fields.get(k, "") for k in ("Package", "Architecture", "Version")
        )
        match = re.fullmatch(
            r"([a-z0-9][a-z0-9+.-]*)(?: \(([0-9A-Za-z.+:~\-]+)\))?",
            fields.get("Source", name),
        )
        if (
            not re.fullmatch(r"[a-z0-9][a-z0-9+.-]*", name)
            or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", arch)
            or not re.fullmatch(r"[0-9A-Za-z.+:~\-]+", version)
            or not match
        ):
            sys.exit("inspect: invalid installed package metadata")
        binary = f"{name}:{arch}" if fields.get("Multi-Arch") == "same" else name
        if binary in packages:
            sys.exit("inspect: duplicate installed package")
        packages[binary] = (arch, version, match[1], match[2] or version)
    if f"libgnutls30t64:{args.architecture}" in packages and not packaged_offsets:
        sys.exit("inspect: installed GnuTLS lacks the authenticated library")
    # THE MODULE IS THE HOST'S, NOT DKMS: run-profiles/Dockerfile.zfs builds
    # `zfs-modules-<release>` with `Provides: zfs-modules`, and
    # run-profiles/prepare-zfs.sh installs it before `zfsutils-linux` so that
    # no compiler is pulled and no header package is installed. A disk carrying
    # `zfs-dkms` instead would have compiled a module the guest never boots,
    # and one without `zfs-modules-<release>` has no module at all.
    if (
        len(packages) <= 200
        or f"linux-image-{release}" not in packages
        or f"zfs-modules-{release}" not in packages
        or packages.get("zfsutils-linux", (None, None))[1] != "2.3.9-0+deb13u1"
    ):
        sys.exit("inspect: package list is missing the expected kernel or ZFS packages")
    layers = {
        "PACKAGES.tsv": "".join(
            "\t".join((name, *fields)) + "\n"
            for name, fields in sorted(packages.items())
        ).encode()
    }
    for filename, path, marker in (
        (
            "LICENSE.openzfs.txt",
            "/usr/share/doc/zfsutils-linux/copyright",
            rb"COMMON DEVELOPMENT AND DISTRIBUTION LICENSE|CDDL",
        ),
        (
            "LICENSE.linux.txt",
            f"/usr/share/doc/linux-image-{release}/copyright",
            rb"GPL",
        ),
        (
            "LICENSE.GPL-2.txt",
            "/usr/share/common-licenses/GPL-2",
            rb"GNU GENERAL PUBLIC LICENSE",
        ),
    ):
        for _ in range(8):
            stat = read_debugfs(f'stat "{path}"')
            if "Type: regular" in stat:
                break
            match = re.search(
                r'^Fast link dest: "([a-zA-Z0-9/+._~\-]+)"$', stat, re.MULTILINE
            )
            if not match:
                sys.exit("inspect: unexpected licence file type")
            path = posixpath.normpath(posixpath.join(posixpath.dirname(path), match[1]))
        else:
            sys.exit("inspect: too many licence symlinks")
        data, errors = debugfs(f'cat "{path}"')
        if errors or not re.search(marker, data, re.IGNORECASE):
            sys.exit(f"inspect: invalid {filename}")
        layers[filename] = data
    for name, data in layers.items():
        if any(
            pattern.search(data)
            for kind, pattern in patterns.items()
            if kind != "swap signature"
        ):
            sys.exit(f"inspect: forbidden content in {name}")
        (root / name).write_bytes(data)


if not bad and args.metadata_dir:
    export_metadata(args.metadata_dir, args.kernel_release)
sys.exit(1 if bad else 0)
