#!/usr/bin/env python3
"""Seal or verify exactly the files the publisher will send to GHCR."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys

CHUNK_BYTES = 1 << 20
DISK_BYTES = 10 << 30
LAYERS = (
    "disk.qcow2",
    "chunks.json",
    "SOURCES.md",
    "PACKAGES.tsv",
    "LICENSE.openzfs.txt",
    "LICENSE.linux.txt",
    "LICENSE.GPL-2.txt",
    "SCRUB.txt",
)


def disk_chunks(path):
    digest = hashlib.sha256()
    chunks = []
    size = 0
    with path.open("rb") as disk:
        while data := disk.read(CHUNK_BYTES):
            digest.update(data)
            chunks.append(hashlib.sha256(data).hexdigest())
            size += len(data)
    return {
        "algorithm": "sha256",
        "chunk_bytes": CHUNK_BYTES,
        "disk_bytes": size,
        "disk_sha256": digest.hexdigest(),
        "chunks": chunks,
    }


def layer_manifest(directory, chunks):
    layers = {}
    for name in LAYERS:
        file = directory / name
        if not file.is_file() or file.is_symlink() or not file.stat().st_size:
            sys.exit(f"bundle: missing or invalid layer {name}")
        with file.open("rb") as layer:
            digest = (
                chunks["disk_sha256"]
                if name == "disk.qcow2"
                else hashlib.file_digest(layer, "sha256").hexdigest()
            )
        layers[name] = {"sha256": digest, "size": file.stat().st_size}
    return layers


def verify_qcow2(file):
    info = json.loads(
        subprocess.check_output(
            ["qemu-img", "info", "-f", "qcow2", "--output=json", file],
            timeout=30,
        )
    )
    if (
        info["virtual-size"] != DISK_BYTES
        or info["format"] != "qcow2"
        or any(key in info for key in ("backing-filename", "full-backing-filename"))
        or "data-file" in info.get("format-specific", {}).get("data", {})
    ):
        sys.exit("bundle: expected a standalone 10 GiB qcow2")
    subprocess.run(
        ["qemu-img", "check", "-q", "-f", "qcow2", file], check=True, timeout=180
    )


def main():
    command, folder, *proof = sys.argv[1:]
    directory = Path(folder)
    disk = directory / "disk.qcow2"
    manifest = directory / "layers.json"
    chunk_map = directory / "chunks.json"
    if not disk.is_file() or disk.is_symlink():
        sys.exit("bundle: missing or invalid disk")
    if command == "create":
        chunks = disk_chunks(disk)
        # Bind the handoff to the disk that passed qemu-img compare and the
        # snapshot boot, rather than re-blessing any file found at this path.
        if proof != [chunks["disk_sha256"]]:
            sys.exit("bundle: disk digest differs from the verified disk")
        chunk_map.write_text(json.dumps(chunks, indent=0) + "\n")
        manifest.write_text(
            json.dumps(layer_manifest(directory, chunks), sort_keys=True) + "\n"
        )
        print(hashlib.sha256(manifest.read_bytes()).hexdigest())
    elif command == "verify":
        if (
            set(p.name for p in directory.iterdir()) != {*LAYERS, "layers.json"}
            or manifest.is_symlink()
        ):
            sys.exit("bundle: unexpected layer inventory")
        saved = manifest.read_bytes()
        if proof != [hashlib.sha256(saved).hexdigest()]:
            sys.exit("bundle: layer manifest differs from the verified build")
        chunks = disk_chunks(disk)
        if json.loads(chunk_map.read_bytes()) != chunks:
            sys.exit("bundle: chunk map differs from the final qcow2")
        if json.loads(saved) != layer_manifest(directory, chunks):
            sys.exit("bundle: layer contents differ from the verified manifest")
        verify_qcow2(disk)
    else:
        sys.exit("bundle: expected create or verify")


if __name__ == "__main__":
    main()
