#!/usr/bin/env python3
"""Print the chunk map scripts/published-disk.py checks a guest's base disk with."""

import hashlib
import json
import subprocess
import sys

CHUNK_BYTES = 1 << 20


def main():
    path = sys.argv[1]
    info = json.loads(subprocess.check_output(
        ["qemu-img", "info", "-f", "qcow2", "--output=json", path], timeout=30))
    size = info["virtual-size"]
    # published-disk.py takes the box as it is: standalone, and a whole number of GiB.
    if (info["format"] != "qcow2" or "backing-filename" in info
            or "data-file" in info.get("format-specific", {}).get("data", {})
            or size % (1 << 30)):
        sys.exit(f"{path}: expected a standalone qcow2 of whole GiB, got {info}")
    whole, chunks, total = hashlib.sha256(), [], 0
    with open(path, "rb") as disk:
        while data := disk.read(CHUNK_BYTES):
            whole.update(data)
            chunks.append(hashlib.sha256(data).hexdigest())
            total += len(data)
    print(json.dumps({"algorithm": "sha256", "chunk_bytes": CHUNK_BYTES, "disk_bytes": total,
                      "disk_sha256": whole.hexdigest(), "chunks": chunks,
                      "virtual_size_gib": size >> 30}, indent=0))


if __name__ == "__main__":
    main()
