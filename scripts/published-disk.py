#!/usr/bin/env python3
"""Select and verify a run profile's published boot disk."""

import fcntl
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

MANIFEST_TYPE = "application/vnd.oci.image.manifest.v1+json"
ARTIFACT_TYPE = "application/vnd.antimatter-studios.vm-disk.v1"
CHUNK_BYTES = 1 << 20


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(value):
    require(re.fullmatch(r"sha256:[a-f0-9]{64}", value), f"invalid digest {value}")
    return value


def selected(pin_path, guest, arch, fingerprint, size):
    pin = json.loads(pin_path.read_bytes())
    # The published disk's partition layout sets the minimum device size.
    if (pin["manifest_digest"] == "UNPUBLISHED" or int(size[:-1]) < pin["virtual_size_gib"]
            or guest != pin["guest"] or arch != pin["architecture"]
            or fingerprint != pin["profile_fingerprint"]):
        return None
    vagrant = pin_path.parent.parent / "vagrant"
    version = pin["box_version"]
    name = f"cloud-image/{guest}"
    # The publisher used the upstream QEMU box. Gate its use on the corresponding
    # pinned release and the harness's repackaged libvirt box checksum.
    if f'"{guest}" => ["{name}", "{version}"]' not in (vagrant / "Vagrantfile").read_text():
        return None
    catalog = json.loads((vagrant / f"boxes/{guest}.json").read_bytes())
    boxes = [provider["checksum"] for entry in catalog["versions"]
             if entry["version"] == version
             for provider in entry["providers"]
             if provider["name"] == "libvirt" and provider["architecture"] == "amd64"
             and provider["checksum_type"] == "sha256"]
    if catalog["name"] != name or boxes != [pin["box_sha256"]]:
        return None
    for script, key in (("disk-tmp.sh", "disk_tmp_sha256"), ("apt-ready.sh", "apt_ready_sha256")):
        if sha256((vagrant / "guest" / script).read_bytes()) != pin[key]:
            return None
    return pin


def curl(url, *args, timeout=30):
    # The token is issued anonymously. curl drops Authorization when a blob
    # redirects to another host. Ignore ~/.curlrc and require HTTPS throughout.
    return ["curl", "-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
            "--connect-timeout", "10", "--max-time", str(timeout), *args, url]


def checked_json(data, expected, label, size=None):
    require(f"sha256:{sha256(data)}" == expected, f"{label} digest mismatch (expected {expected})")
    require(size is None or len(data) == size, f"{label} size mismatch")
    return json.loads(data)


def layer(manifest, title, media_type):
    matches = [entry for entry in manifest["layers"]
               if entry.get("annotations", {}).get("org.opencontainers.image.title") == title]
    require(len(matches) == 1 and matches[0]["mediaType"] == media_type,
            f"unexpected OCI layer for {title}")
    entry = matches[0]
    require(type(entry["size"]) is int and entry["size"] > 0, f"invalid {title} size")
    return digest(entry["digest"]), entry["size"]


def manifest_layers(manifest_bytes, expected):
    manifest = checked_json(manifest_bytes, expected, "OCI manifest")
    require(manifest["schemaVersion"] == 2 and manifest["artifactType"] == ARTIFACT_TYPE,
            "unexpected OCI artifact type")
    disk = layer(manifest, "disk.qcow2", "application/vnd.antimatter-studios.qcow2")
    chunks = layer(manifest, "chunks.json", "application/vnd.antimatter-studios.chunk-map.v1+json")
    return disk, chunks


def disk_spec(disk_layer, chunk_layer, chunk_bytes):
    disk_digest, disk_size = disk_layer
    chunk_digest, chunk_size = chunk_layer
    chunks = checked_json(chunk_bytes, chunk_digest, "chunk map", chunk_size)
    hashes = chunks["chunks"]
    require(chunks["algorithm"] == "sha256" and chunks["chunk_bytes"] == CHUNK_BYTES
            and chunks["disk_bytes"] == disk_size and chunks["disk_sha256"] == disk_digest[7:]
            and len(hashes) == (disk_size + CHUNK_BYTES - 1) // CHUNK_BYTES,
            "chunk map disagrees with the OCI disk descriptor")
    return disk_digest, disk_size, hashes


def verify_disk(stream, spec, output=None):
    expected, remaining, hashes = spec
    whole = hashlib.sha256()
    for index, chunk_hash in enumerate(hashes):
        size = min(remaining, CHUNK_BYTES)
        data = stream.read(size)
        require(len(data) == size, f"disk download or cache entry ended at chunk {index}")
        require(sha256(data) == chunk_hash, f"disk chunk {index} digest mismatch")
        if output is not None:
            output.write(data)
        whole.update(data)
        remaining -= size
    require(not stream.read(1), "disk exceeds the manifest size")
    require(f"sha256:{whole.hexdigest()}" == expected, f"whole disk digest mismatch (expected {expected})")


def download(directory, pin, expected):
    repo = pin["repository"]
    registry = f"https://ghcr.io/v2/{repo}"
    token_url = f"https://ghcr.io/token?service=ghcr.io&scope=repository:{repo}:pull"
    token = json.loads(subprocess.check_output(curl(token_url)))["token"]
    require(isinstance(token, str) and token and not any(char.isspace() for char in token),
            "invalid anonymous registry token")
    auth = ["-H", f"Authorization: Bearer {token}"]
    manifest_bytes = subprocess.check_output(curl(
        f"{registry}/manifests/{expected}", *auth, "-H", f"Accept: {MANIFEST_TYPE}"))
    disk_layer, chunk_layer = manifest_layers(manifest_bytes, expected)
    chunk_bytes = subprocess.check_output(curl(f"{registry}/blobs/{chunk_layer[0]}", *auth))
    spec = disk_spec(disk_layer, chunk_layer, chunk_bytes)
    disk = directory / "disk.qcow2"
    with disk.open("wb") as output, subprocess.Popen(
            curl(f"{registry}/blobs/{spec[0]}", *auth, timeout=300), stdout=subprocess.PIPE) as fetch:
        try:
            verify_disk(fetch.stdout, spec, output)
        except BaseException:
            fetch.kill()
            raise
        require(fetch.wait() == 0, "registry disk transfer failed")
    info = json.loads(subprocess.check_output(
        ["qemu-img", "info", "-f", "qcow2", "--output=json", disk], timeout=30))
    require(info["format"] == "qcow2" and info["virtual-size"] == pin["virtual_size_gib"] << 30
            and "backing-filename" not in info and "full-backing-filename" not in info
            and "data-file" not in info.get("format-specific", {}).get("data", {}),
            "expected a standalone qcow2 of the pinned virtual size")
    disk.chmod(0o444)
    (directory / "manifest.json").write_bytes(manifest_bytes)
    (directory / "chunks.json").write_bytes(chunk_bytes)


def cached_disk(cache, pin):
    expected = digest(pin["manifest_digest"])
    cache.mkdir(parents=True, exist_ok=True)
    name = expected[7:]
    dest = cache / name
    # Multiple machine locks can lead here. The kernel releases this lock
    # even when an interrupted downloader cannot clean up its staging file.
    with (cache / f"{name}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        stage = cache / f".{name}.partial"
        if stage.exists():
            shutil.rmtree(stage)
        if dest.exists():
            try:
                disk_layer, chunk_layer = manifest_layers((dest / "manifest.json").read_bytes(), expected)
                spec = disk_spec(disk_layer, chunk_layer, (dest / "chunks.json").read_bytes())
                with (dest / "disk.qcow2").open("rb") as stream:
                    verify_disk(stream, spec)
            except ValueError as error:
                raise ValueError(f"{dest}: {error}") from error
        else:
            stage.mkdir(mode=0o700)
            try:
                download(stage, pin, expected)
                stage.rename(dest)
            finally:
                if stage.exists():
                    shutil.rmtree(stage)
    return dest / "disk.qcow2"


def main():
    pin_path, cache, guest, arch, fingerprint, size = sys.argv[1:]
    pin = selected(Path(pin_path), guest, arch, fingerprint, size)
    if pin:
        print(cached_disk(Path(cache).resolve() / "published-disks", pin))


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        # CalledProcessError's default text embeds the Authorization argument.
        sys.exit(f"vm: published disk {error.cmd[0]} failed (exit {error.returncode}). No VM was started.")
    except subprocess.TimeoutExpired as error:
        sys.exit(f"vm: published disk {error.cmd[0]} timed out. No VM was started.")
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f"vm: published disk: {error}. No VM was started.")
