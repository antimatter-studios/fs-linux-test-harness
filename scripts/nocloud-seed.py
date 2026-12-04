#!/usr/bin/env python3
"""Write a two-file NoCloud ISO without requiring an ISO authoring tool."""

from pathlib import Path
import struct
import sys
import uuid

BLOCK = 2048
STAMP = bytes((126, 1, 1, 0, 0, 0, 0))


def both(value, code):
    return struct.pack("<" + code, value) + struct.pack(">" + code, value)


def record(extent, size, name, directory=False, extensions=b""):
    body = (b"\0" + both(extent, "I") + both(size, "I") + STAMP
            + bytes((2 if directory else 0, 0, 0)) + both(1, "H")
            + bytes((len(name),)) + name + (b"\0" if len(name) % 2 == 0 else b"")
            + extensions)
    return bytes((len(body) + 1,)) + body


def rr(signature, data):
    return signature + bytes((4 + len(data), 1)) + data


def permissions(mode, links):
    return rr(b"PX", b"".join(both(value, "I") for value in (mode, links, 0, 0)))


def write_seed(directory, hostname):
    public_key = (directory / "ssh-key.pub").read_text().strip()
    user_data = f"""#cloud-config
users:
  - name: flth
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - {public_key}
ssh_pwauth: false
ssh_deletekeys: true
ssh_genkeytypes: [ed25519]
""".encode()
    meta_data = f"instance-id: flth-{uuid.uuid4()}\nlocal-hostname: {hostname}\n".encode()

    # Sectors 16–22 contain the descriptors, path tables, root and two files.
    # Rock Ridge names preserve the lower-case filenames NoCloud expects.
    volume = bytearray(BLOCK)
    volume[:7] = b"\x01CD001\x01"
    volume[8:72] = b" " * 32 + b"cidata".ljust(32)
    volume[80:88] = both(24, "I")
    volume[120:132] = both(1, "H") + both(1, "H") + both(BLOCK, "H")
    volume[132:156] = both(10, "I") + struct.pack("<II", 18, 0) + struct.pack(">II", 19, 0)
    volume[156:190] = record(20, BLOCK, b"\0", directory=True)
    volume[881] = 1

    susp = rr(b"SP", b"\xbe\xef\0") + rr(b"ER", b"\x0a\0\0\x01RRIP_1991A")
    directory_mode = permissions(0o40755, 2)
    root = record(20, BLOCK, b"\0", directory=True, extensions=susp + directory_mode)
    root += record(20, BLOCK, b"\x01", directory=True, extensions=directory_mode)
    for extent, name, data in ((21, b"user-data", user_data), (22, b"meta-data", meta_data)):
        identifier = name.upper().replace(b"-", b"_") + b";1"
        root += record(extent, len(data), identifier,
                       extensions=permissions(0o100644, 1) + rr(b"NM", b"\0" + name))

    with (directory / "seed.iso").open("wb") as seed:
        seed.seek(16 * BLOCK)
        for block in (volume, b"\xffCD001\x01", struct.pack("<BBIHBB", 1, 0, 20, 1, 0, 0),
                      struct.pack(">BBIHBB", 1, 0, 20, 1, 0, 0), root, user_data, meta_data, b""):
            if len(block) > BLOCK:
                raise ValueError("NoCloud seed block is too large")
            seed.write(block.ljust(BLOCK, b"\0"))


if __name__ == "__main__":
    write_seed(Path(sys.argv[1]), sys.argv[2])
