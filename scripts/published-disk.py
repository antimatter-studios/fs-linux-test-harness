#!/usr/bin/env python3
"""Select and verify a run profile's published boot disk."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

MANIFEST_TYPE = "application/vnd.oci.image.manifest.v1+json"
ARTIFACT_TYPE = "application/vnd.antimatter-studios.vm-disk.v1"
BOOT_LAYERS = (
    ("vmlinuz", "application/vnd.antimatter-studios.kernel.v1"),
    ("initrd.img", "application/vnd.antimatter-studios.initrd.v1"),
    ("cmdline", "application/vnd.antimatter-studios.cmdline.v1"),
)
CHUNK_BYTES = 1 << 20
DISK_ATTEMPTS = 3
DISK_RETRY_WAIT = 2


class TransferEnded(ValueError):
    """The bytes stopped early. Unlike wrong bytes, this is worth another try."""


class WrongBytes(ValueError):
    """The bytes are not the pinned disk's."""


class RangeGone(TransferEnded):
    """The server has no bytes where the transfer would continue."""


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(value):
    require(re.fullmatch(r"sha256:[a-f0-9]{64}", value), f"invalid digest {value}")
    return value


def source_root(root):
    """The tree carrying guest/ and guest-disks/boxes, even from a scratch harness."""
    if (root / "guest").is_dir() and (root / "guest-disks" / "boxes").is_dir():
        return root
    return Path(__file__).resolve().parent.parent


def selected(pin_path, guest, arch, fingerprint, size):
    pin = json.loads(pin_path.read_bytes())
    # The published disk's partition layout sets the minimum device size.
    if (pin["manifest_digest"] == "UNPUBLISHED" or int(size[:-1]) < pin["virtual_size_gib"]
            or guest != pin["guest"] or arch != pin["architecture"]
            or fingerprint != pin["profile_fingerprint"]):
        return None
    root = source_root(pin_path.parent.parent)
    version = pin["box_version"]
    # Match the checked-in release and checksum for this guest architecture.
    box_arch = {"x86_64": "amd64", "aarch64": "arm64"}[arch]
    if box_checksum(root / "guest-disks" / "boxes", guest, version, box_arch) != pin["box_sha256"]:
        return None
    for script, key in (("disk-tmp.sh", "disk_tmp_sha256"), ("apt-ready.sh", "apt_ready_sha256")):
        if sha256((root / "guest" / script).read_bytes()) != pin[key]:
            return None
    return pin


# A guest's base disk: the box's own disk, published unchanged. The harness
# provisions it on every boot (lib/engine-qemu.sh), so no guest script is in it.
GUEST_SOURCES = {
    # name: (box name, public source URL)
    "rpi": ("christhomas/vagrant-rpi-bookworm-arm64",
            "https://github.com/christhomas/vagrant-rpi-bookworm-arm64/releases/download/v1.0.0/rpi-arm64.box"),
}


def box_checksum(boxes, guest, version, box_arch):
    name = f"cloud-image/{guest}"
    catalog = json.loads((boxes / f"{guest}.json").read_bytes())
    boxes = [provider["checksum"] for entry in catalog["versions"]
             if entry["version"] == version
             for provider in entry["providers"]
             if provider["name"] == "libvirt" and provider["architecture"] == box_arch
             and provider["checksum_type"] == "sha256"]
    if catalog["name"] != name or len(boxes) != 1:
        return None
    return boxes[0]


def selected_guest(pin_path, guest, arch, size):
    """A guest's base disk when its pin still names a checked-in box source."""
    pin = json.loads(pin_path.read_bytes())
    if (pin["manifest_digest"] == "UNPUBLISHED" or int(size[:-1]) < pin["virtual_size_gib"]
            or guest != pin["guest"] or arch != pin["architecture"]):
        return None
    boxes = source_root(pin_path.parent.parent) / "guest-disks" / "boxes"
    box_arch = {"x86_64": "amd64", "aarch64": "arm64"}[arch]
    if pin["guest"] == "rpi":
        box, url = GUEST_SOURCES["rpi"]
        if box_arch != "arm64" or pin["box_name"] != box or pin["box_url"] != url:
            return None
        # The release's own recorded digest, checked in beside the pin.
        source = json.loads((boxes / "rpi.json").read_bytes())
        if (source.get("name") != box or source.get("url") != url
                or source.get("sha256") != pin["box_sha256"]):
            return None
        return pin
    if box_checksum(boxes, guest, pin["box_version"], box_arch) != pin["box_sha256"]:
        return None
    return pin


def curl(url, *args):
    # The token is issued anonymously. curl drops Authorization when a blob
    # redirects to another host. Ignore ~/.curlrc and require HTTPS throughout.
    # HTTP/1.1, because ghcr.io drops a long blob stream over HTTP/2 with
    # `curl: (92) ... PROTOCOL_ERROR` part-way, and the transfer then restarted
    # from its first chunk: run 49150229479's debian-13 core smoke spent 69
    # minutes on three tries that each ended that way before its guest booted.
    return ["curl", "-q", "-fsSL", "--http1.1", "--proto", "=https", "--proto-redir", "=https",
            "--connect-timeout", "10", *args, url]


def request(directory, url, *args):
    # Into a file: curl empties it before each retry, where a pipe would keep the
    # part an interrupted try had already sent. The directory is private, and the
    # token does not stay in it.
    answer = directory / "answer"
    # --retry-all-errors adds what --retry leaves out, such as a connection reset.
    try:
        subprocess.run(curl(url, "--max-time", "30", "--retry", "5", "--retry-delay", "2",
                            "--retry-connrefused", "--retry-all-errors",
                            "-o", str(answer), *args), check=True)
        return answer.read_bytes()
    finally:
        answer.unlink(missing_ok=True)


def authorization(directory, repo):
    token_url = f"https://ghcr.io/token?service=ghcr.io&scope=repository:{repo}:pull"
    token = json.loads(request(directory, token_url))["token"]
    require(isinstance(token, str) and token and not any(char.isspace() for char in token),
            "invalid anonymous registry token")
    return ["-H", f"Authorization: Bearer {token}"]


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


def manifest_layers(manifest_bytes, expected, boot=False):
    manifest = checked_json(manifest_bytes, expected, "OCI manifest")
    require(manifest["schemaVersion"] == 2 and manifest["artifactType"] == ARTIFACT_TYPE,
            "unexpected OCI artifact type")
    disk = layer(manifest, "disk.qcow2", "application/vnd.antimatter-studios.qcow2")
    chunks = layer(manifest, "chunks.json", "application/vnd.antimatter-studios.chunk-map.v1+json")
    boot_files = [(title, *layer(manifest, title, media_type))
                  for title, media_type in BOOT_LAYERS] if boot else []
    return disk, chunks, boot_files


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


class Received:
    """The verified chunks at the start of the disk file, and their running hash."""

    def __init__(self):
        self.restart()

    def restart(self):
        self.chunks = 0
        self.whole = hashlib.sha256()


def verify_disk(stream, spec, output=None, received=None):
    expected, disk_size, hashes = spec
    received = received or Received()
    first = index = received.chunks
    while index < len(hashes):
        size = min(disk_size - index * CHUNK_BYTES, CHUNK_BYTES)
        resuming = index == first > 0
        # A full chunk even where a short one is due, to recognise the first below.
        data = stream.read(CHUNK_BYTES if resuming else size)
        if resuming and sha256(data) == hashes[0] != hashes[index]:
            # The server ignored the range and is sending the whole disk.
            received.restart()
            output.seek(0)
            output.truncate()
            index = 0
            size = CHUNK_BYTES
        if len(data) < size:
            raise TransferEnded(f"disk download or cache entry ended at chunk {index}")
        if sha256(data) != hashes[index]:
            raise WrongBytes(f"disk chunk {index} digest mismatch")
        if output is not None:
            output.write(data)
            received.whole.update(data)
        index += 1
        received.chunks = index
    if stream.read(1):
        raise WrongBytes("disk exceeds the manifest size")
    # A cached disk needs no second hash: the pinned manifest vouches for the chunk
    # map, and the map's hashes cover every byte.
    require(output is None or f"sha256:{received.whole.hexdigest()}" == expected,
            f"whole disk digest mismatch (expected {expected})")


def transfer_disk(disk, url, auth, spec, received):
    # Slow is allowed, stopped is not: a fixed limit would fail a working slow link.
    # Keep curl's final URL off the disk stream and out of logs. A registry
    # redirect can carry a signed URL, so report only the serving hostname.
    start = received.chunks * CHUNK_BYTES
    command = curl(url, "--speed-limit", "100000", "--speed-time", "60",
                   "--no-show-error", "--write-out", "%{stderr}%{url_effective}\n%{http_code}",
                   *(["--range", f"{start}-"] if start else []), *auth)
    began = time.monotonic()
    with tempfile.TemporaryFile(dir=disk.parent) as report, disk.open("ab") as output:
        # Only whole verified chunks are ever written, so the file ends at `start`.
        require(output.tell() == start, "the partial disk is not the size of its verified chunks")
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=report) as fetch:
            try:
                verify_disk(fetch.stdout, spec, output, received)
            except TransferEnded as error:
                fetch.stdout.close()
                status = fetch.wait()
                report.seek(0)
                final_url, _, http_code = report.read().decode(errors="replace").partition("\n")
                try:
                    endpoint = urlsplit(final_url).hostname
                except ValueError:
                    endpoint = None
                runner = os.environ.get("RUNNER_NAME") or os.uname().nodename
                kind = RangeGone if start and http_code.strip() == "416" else TransferEnded
                raise kind(f"{error} (curl exit {status}, "
                           f"endpoint {endpoint or urlsplit(url).hostname}, runner {runner}, "
                           f"after {time.monotonic() - began:.0f} s)") from None
            except BaseException:
                fetch.kill()
                raise
            # Every byte arrived and matched, so curl's own status adds nothing to that.
            fetch.wait()


def download(directory, pin, expected):
    repo = pin["repository"]
    registry = f"https://ghcr.io/v2/{repo}"
    auth = authorization(directory, repo)
    boot = pin.get("guest") == "rpi"
    manifest_bytes = request(
        directory, f"{registry}/manifests/{expected}", *auth, "-H", f"Accept: {MANIFEST_TYPE}")
    disk_layer, chunk_layer, boot_files = manifest_layers(manifest_bytes, expected, boot)
    chunk_bytes = request(directory, f"{registry}/blobs/{chunk_layer[0]}", *auth)
    for title, expected_digest, size in boot_files:
        data = request(directory, f"{registry}/blobs/{expected_digest}", *auth)
        require(len(data) == size and f"sha256:{sha256(data)}" == expected_digest,
                f"{title} digest mismatch (expected {expected_digest})")
        (directory / title).write_bytes(data)
    spec = disk_spec(disk_layer, chunk_layer, chunk_bytes)
    disk = directory / "disk.qcow2"
    received = Received()
    for attempt in range(1, DISK_ATTEMPTS + 1):
        resumed = received.chunks > 0
        try:
            transfer_disk(disk, f"{registry}/blobs/{spec[0]}", auth, spec, received)
            break
        except (TransferEnded, WrongBytes) as error:
            # Wrong bytes in a whole transfer are final. After a resume, one whole
            # transfer decides: the server may hold another file than it did before.
            wrong = isinstance(error, WrongBytes)
            if attempt == DISK_ATTEMPTS or (wrong and not resumed):
                raise
            if wrong or isinstance(error, RangeGone):
                received.restart()
                disk.unlink()
            print(f"[vm] published disk: {error}; trying again from chunk {received.chunks}",
                  file=sys.stderr)
            time.sleep(DISK_RETRY_WAIT)
            # The last token may have expired during a long transfer.
            auth = authorization(directory, repo)
    info = json.loads(subprocess.check_output(
        ["qemu-img", "info", "-f", "qcow2", "--output=json", disk], timeout=30))
    require(info["format"] == "qcow2" and info["virtual-size"] == pin["virtual_size_gib"] << 30
            and "backing-filename" not in info and "full-backing-filename" not in info
            and "data-file" not in info.get("format-specific", {}).get("data", {}),
            "expected a standalone qcow2 of the pinned virtual size")
    disk.chmod(0o444)
    (directory / "manifest.json").write_bytes(manifest_bytes)
    (directory / "chunks.json").write_bytes(chunk_bytes)
    # On disk before the rename makes the entry visible, so a crash cannot leave a
    # complete-looking entry with missing bytes.
    for path in (disk, directory / "manifest.json", directory / "chunks.json",
                 *(directory / title for title, _, _ in boot_files), directory):
        sync(path)


def sync(path):
    handle = os.open(path, os.O_RDONLY)
    try:
        os.fsync(handle)
    finally:
        os.close(handle)


def verify_cached(dest, expected, boot):
    disk_layer, chunk_layer, boot_files = manifest_layers(
        (dest / "manifest.json").read_bytes(), expected, boot)
    spec = disk_spec(disk_layer, chunk_layer, (dest / "chunks.json").read_bytes())
    with (dest / "disk.qcow2").open("rb") as stream:
        verify_disk(stream, spec)
    for title, expected_digest, size in boot_files:
        data = (dest / title).read_bytes()
        require(len(data) == size and f"sha256:{sha256(data)}" == expected_digest,
                f"cached {title} digest mismatch (expected {expected_digest})")


def cached_disk(cache, pin):
    expected = digest(pin["manifest_digest"])
    boot = pin.get("guest") == "rpi"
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
                verify_cached(dest, expected, boot)
            except (ValueError, FileNotFoundError) as error:
                print(f"[vm] published disk: deleting a damaged cache entry ({dest}: {error})",
                      file=sys.stderr)
                shutil.rmtree(dest)
        if not dest.exists():
            stage.mkdir(mode=0o700)
            try:
                download(stage, pin, expected)
                stage.rename(dest)
                sync(cache)
            finally:
                if stage.exists():
                    shutil.rmtree(stage)
    return dest / "disk.qcow2"


def main():
    if sys.argv[1:2] == ["guest"]:
        # guest PIN CACHE GUEST ARCH SIZE: a guest's base disk, with no profile.
        pin_path, cache, guest, arch, size = sys.argv[2:]
        pin = selected_guest(Path(pin_path), guest, arch, size)
        if pin:
            print(cached_disk(Path(cache).resolve() / "published-disks", pin))
        return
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
