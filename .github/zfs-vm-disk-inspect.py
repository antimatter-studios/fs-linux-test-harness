#!/usr/bin/env python3
"""Inspect a sealed guest disk without mounting or booting it.

usage: zfs-vm-disk-inspect.py RAW_DISK BUILDER_MACHINE_ID KEY_BLOB...

debugfs reads the root filesystem read-only. Every stored byte of the disk is
also searched for private keys, the builder's keys and common token forms, so
a deleted file whose blocks survived is found too. Any finding exits 1.
"""
import json
import os
import re
import subprocess
import sys

raw, machine_id, *blobs = sys.argv[1:]
if not re.fullmatch(r"[0-9a-f]{32}", machine_id) or not blobs or not all(len(b) > 40 for b in blobs):
    sys.exit("inspect: the builder's machine-id and key blobs are required")

table = json.loads(subprocess.check_output(["sfdisk", "--json", raw]))["partitiontable"]
root = max(table["partitions"], key=lambda p: p["size"])
offset = root["start"] * table.get("sectorsize", 512)
source = f"{raw}?offset={offset}"
bad = 0


def report(good, what):
    global bad
    bad += not good
    print(f"scrub {'ok  ' if good else 'FAIL'} {what}")


def debugfs(command):
    done = subprocess.run(["debugfs", "-R", command, source], check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    lines = [l for l in done.stderr.decode(errors="replace").splitlines() if l and not l.startswith("debugfs ")]
    return done.stdout, lines


def entries(path):
    """(mode, name, size) of a directory, or None when it does not exist."""
    out, errors = debugfs(f'ls -p "{path}"')
    if errors:
        if any("File not found" in e for e in errors):
            return None
        sys.exit(f"inspect: cannot list {path}: {errors}")
    found = []
    for line in out.decode(errors="surrogateescape").splitlines():
        f = line.split("/")
        if len(f) >= 7 and f[5] not in (".", ".."):
            found.append((int(f[2], 8), f[5], int(f[6] or 0)))
    return found


def walk(path):
    for mode, name, size in entries(path) or []:
        full = f"{path.rstrip('/')}/{name}"
        yield mode, full, size
        if mode & 0o170000 == 0o040000:
            yield from walk(full)


# Prove the reader works before absence means anything.
out, errors = debugfs('cat "/etc/os-release"')
report(not errors and b"VERSION_CODENAME=trixie" in out, "the root filesystem is readable and is Debian 13")
etc_ssh = entries("/etc/ssh")
report(etc_ssh is not None and any(n == "sshd_config" for _, n, _ in etc_ssh), "/etc/ssh is readable")
report(not [n for _, n, _ in etc_ssh or [] if n.startswith("ssh_host_")], "no SSH host keys")

homes = ["/root"] + [f"/home/{n}" for m, n, _ in entries("/home") or [] if m & 0o170000 == 0o040000]
held = [p for h in homes for _, p, s in walk(f"{h}/.ssh") if s]
report(not held, f"no authorized keys or other .ssh files in {' '.join(homes)} {held or ''}")
history = [p for h in homes for _, p, s in walk(h) if s and p.endswith("_history")]
report(not history, f"no shell history {history or ''}")
tokens = [p for h in homes for _, p, s in walk(h)
          if os.path.basename(p) in (".netrc", ".git-credentials", ".npmrc", "credentials", "config.json")]
report(not tokens, f"no credential files in home directories {tokens or ''}")
report(entries("/root") is not None, "/root is readable")

sizes = {n: s for _, n, s in entries("/etc") or []}
report(sizes.get("machine-id") == 0, f"/etc/machine-id is empty (size {sizes.get('machine-id')})")
report("hostid" not in sizes, "no /etc/hostid")
for path, names in (("/var/lib/dbus", ["machine-id"]), ("/var/lib/systemd", ["random-seed", "credential.secret"]),
                    ("/var/lib/dkms", ["mok.key"]), ("/etc/cloud/cloud.cfg.d", ["99_vagrant.cfg"])):
    here = {n for _, n, _ in entries(path) or []}
    report(not here & set(names), f"{path}: none of {' '.join(names)}")
logs = [p for m, p, s in walk("/var/log") if m & 0o170000 == 0o100000 and s]
report(entries("/var/log") is not None and not logs, f"no log contents {logs or ''}")
logins = [p for m, p, s in walk("/var/lib/wtmpdb") if m & 0o170000 == 0o100000 and s]
report(not logins, f"no login records {logins or ''}")
report(not entries("/var/lib/cloud/instances"), "no cloud-init instance data")
for path in ("/tmp", "/var/tmp"):
    report(not entries(path), f"{path} is empty {entries(path) or ''}")

patterns = {
    "private key": re.compile(rb"-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----\r?\n(?:[A-Za-z0-9+/=]{60,}\r?\n)"),
    "GitHub token": re.compile(rb"gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{60}"),
    "AWS key": re.compile(rb"(?<![A-Z0-9])AKIA(?!IOSFODNN7EXAMPLE)[A-Z0-9]{16}(?![A-Z0-9])"),
    "builder key": re.compile(b"|".join(re.escape(b.encode()) for b in blobs)),
    "builder machine-id": re.compile(machine_id.encode()),
}
hits = {}
step, overlap = 16 << 20, 8192
with open(raw, "rb", buffering=0) as disk:
    fd, end, pos = disk.fileno(), os.fstat(disk.fileno()).st_size, 0
    scanned = 0
    while pos < end:
        try:
            pos = os.lseek(fd, pos, os.SEEK_DATA)
        except OSError:
            break
        hole, tail, base = os.lseek(fd, pos, os.SEEK_HOLE), b"", pos
        while pos < hole:
            data = os.pread(fd, min(step, hole - pos), pos)
            block, base = tail + data, pos - len(tail)
            for name, pattern in patterns.items():
                for m in pattern.finditer(block):
                    hits.setdefault(name, set()).add(base + m.start())
            scanned += len(data)
            pos += len(data)
            tail = block[-overlap:]
report(scanned > 500_000_000, f"searched {scanned} stored bytes, deleted blocks included")

stats = debugfs("stats -h")[0].decode(errors="replace")
bs = int(re.search(r"Block size:\s+(\d+)", stats).group(1))


def owner(at):
    if not offset <= at < offset + root["size"] * 512:
        return "outside the root filesystem"
    block = (at - offset) // bs
    inode = debugfs(f"icheck {block}")[0].decode().splitlines()[-1].split()[-1]
    if not inode.isdigit():
        return "no file"
    name = debugfs(f"ncheck {inode}")[0].decode(errors="replace").splitlines()[-1].split("\t")[-1]
    return f"inode {inode} {name}"


# The builder's machine-id and public keys are not secrets, and ext4's journal
# and blocks freed inside a disk cluster may still name them: no file may hold
# them, and leftovers are only reported. A private key or token is fatal
# wherever it lies, except the published examples inside Debian's own packages.
for name in patterns:
    where = sorted({owner(a) for a in hits.get(name, ())})
    if name.startswith("builder"):
        kept = [w for w in where if not (w.startswith(("no file", "inode 7 ", "inode 8 ")))]
        print(f"scrub note {name}: {len(hits.get(name, ()))} raw leftovers {where}")
        report(not kept, f"no file holds the {name} {kept or ''}")
    else:
        shipped = [w for w in where if re.match(r"inode \d+ /+usr/(share|lib)/", w)]
        if shipped:
            print(f"scrub note {name}: examples shipped in packages {shipped}")
        kept = [w for w in where if w not in shipped]
        report(not kept, f"no {name} anywhere on the disk {kept or ''}")
sys.exit(1 if bad else 0)
