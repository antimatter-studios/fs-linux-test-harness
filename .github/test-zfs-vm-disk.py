#!/usr/bin/env python3
"""VM-free scrub regressions. Requires Linux e2fsprogs, sfdisk and fallocate."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ENV = dict(os.environ, PATH=os.environ["PATH"] + ":/usr/sbin:/sbin")
OFFSET = 128 << 20
BLOCK = 4096
CONTENT_KEY = "amd64-box" + "f" * 16 + "-kfixture-zfsfixture-r" + "f" * 16
MACHINE_ID = "f1" * 16
BUILDER_KEY = "fixture" * 8
HOST_KEYS = ["host-fixture-one" * 4, "host-fixture-two" * 4]
# Shape only, deliberately invalid as key material.
PRIVATE_MARKER = b"-----BEGIN OPENSSH PRIVATE KEY-----\n" + b"A" * 64 + b"\n"


def run(*args, **kwargs):
    return subprocess.run(
        args, env=ENV, capture_output=True, check=True, **kwargs
    ).stdout


class RootCopyTest(unittest.TestCase):
    def test_root_copy_thaws_and_unmounts_on_success_and_tar_failure(self):
        trial = (HERE / "zfs-vm-disk-trial.sh").read_text()
        start = trial.index("copy_root() (\n")
        end = trial.index("\n)\n", start) + len("\n)\n")
        command = trial[start:end] + r"""
mktemp() { command mktemp -d "$FIXTURE/source.XXXXXXXX"; }
mount() {
    printf 'mount %s\n' "$*" >> "$FIXTURE/events"
    if [ "$1" = --bind ]; then
        mkdir -p "$3"/{sys,tmp,var/tmp,var/lib/fs-linux-test-harness/boot-tmp}
        touch "$3/tmp/.underlying" "$3/var/tmp/.scratch"
        echo root-data > "$3/fixture"
    fi
}
mountpoint() { test -f "$2/fixture"; }
umount() {
    printf 'unmount\n' >> "$FIXTURE/events"
    find "$1" -mindepth 1 -delete
}
fsfreeze() { printf '%s\n' "$1" >> "$FIXTURE/events"; }
tar() {
    test "$(tail -n 1 "$FIXTURE/events")" = --freeze
    command tar "$@"
    case "$*:$TAR_FAILURE" in
        *" -cpf "*:archive) return 1 ;;
        *" -xpf "*:extract) return 2 ;;
    esac
}
copy_root "$FIXTURE/destination"
"""
        for failure, status in (("", 0), ("archive", 1), ("extract", 2)):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                target = root / "destination"
                target.mkdir()
                copied = subprocess.run(
                    ["bash", "-e", "-o", "pipefail", "-c", command],
                    env=dict(ENV, FIXTURE=tmp, TAR_FAILURE=failure),
                    capture_output=True,
                    check=False,
                )
                self.assertEqual(copied.returncode, status, copied.stderr)
                events = (root / "events").read_text().splitlines()
                self.assertEqual(len(events), 6)
                for event, prefix in zip(
                    events[:3],
                    (
                        "mount --bind / ",
                        "mount --make-private ",
                        "mount -o remount,bind,ro ",
                    ),
                    strict=True,
                ):
                    self.assertTrue(event.startswith(prefix), events)
                self.assertEqual(events[3:], ["--freeze", "--unfreeze", "unmount"])
                self.assertEqual(list(root.glob("source.*")), [])
                self.assertEqual((target / "fixture").read_text(), "root-data\n")
                for path in ("sys", "tmp", "var/tmp"):
                    self.assertEqual(list((target / path).iterdir()), [])


class ScrubTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.raw = Path(scratch.name) / "disk.raw"
        self.make_disk(32)

    def make_disk(self, mib, architecture="amd64"):
        if architecture == "arm64":
            root_type = "B921B045-1DF0-41C3-AF44-4C6F280D3FAE"
            bios_partition = ""
        else:
            root_type = "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709"
            bios_partition = f"{self.raw}14 : start=2048, size=6144, type=21686148-6449-6E6F-744E-656564454649\n"
        with self.raw.open("wb") as disk:
            disk.truncate(OFFSET + (mib << 20) + 40 * 512)
        run(
            "sfdisk",
            self.raw,
            input=f"""label: gpt
first-lba: 2048
{self.raw}1 : start=262144, size={mib * 2048}, type={root_type}
{bios_partition}{self.raw}15 : start=8192, size=253952, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
""".encode(),
        )
        tree = self.raw.with_name("root")
        for name in (
            "etc/ssh",
            "usr/lib",
            "root",
            "home",
            "var/log",
            "tmp",
            "var/tmp",
            "var/lib/dkms/zfs/v/kernel/x86_64/log",
            "var/lib/cloud",
            "var/crash",
            "var/lib/systemd/coredump",
            "var/lib/dpkg",
            "usr/share/doc/zfsutils-linux",
            "usr/share/doc/linux-image-6.12-fixture",
            "usr/share/common-licenses",
        ):
            (tree / name).mkdir(parents=True)
        (tree / "etc/ssh/sshd_config").touch()
        (tree / "etc/machine-id").touch()
        (tree / "usr/lib/os-release").write_text("VERSION_CODENAME=trixie\n")
        (tree / "etc/os-release").symlink_to("../usr/lib/os-release")
        run(
            "mke2fs",
            "-q",
            "-F",
            "-t",
            "ext4",
            "-b",
            str(BLOCK),
            "-E",
            f"offset={OFFSET}",
            "-d",
            tree,
            self.raw,
            str(mib * 256),
        )
        shutil.rmtree(tree)
        with self.raw.open("rb") as disk:
            digest = hashlib.sha256()
            for _ in range(128):
                digest.update(disk.read(1 << 20))
            disk.seek(-40 * 512, os.SEEK_END)
            digest.update(disk.read())
        self.outside = digest.hexdigest()

    def fresh_digest(self):
        with self.raw.open("rb") as disk:
            return hashlib.file_digest(disk, "sha256").hexdigest()

    def debugfs(self, command, *args):
        return run("debugfs", *args, "-R", command, f"{self.raw}?offset={OFFSET}")

    def run_inspector(
        self, *args, env=ENV, script=HERE / "zfs-vm-disk-inspect.py", sealed=None
    ):
        return subprocess.run(
            [
                "python3",
                "-I",
                script,
                self.raw,
                MACHINE_ID,
                BUILDER_KEY,
                "--outside-sha256",
                self.outside,
                "--sealed-sha256",
                sealed or self.fresh_digest(),
                *args,
            ],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def inspect(self, *args):
        result = self.run_inspector(*args)
        self.assertEqual(
            result.returncode, int("scrub FAIL " in result.stdout), result.stderr
        )
        self.assertIn("scrub ok   searched", result.stdout)
        return result.stdout

    def seal(
        self, *args, env=ENV, fresh=None, script=HERE / "zfs-vm-disk-inspect.py", **kwargs
    ):
        return subprocess.run(
            [
                "python3",
                "-I",
                script,
                "--seal",
                self.raw,
                "--fresh-sha256",
                fresh or self.fresh_digest(),
                *args,
            ],
            env=env,
            capture_output=True,
            **kwargs,
        )

    def put(self, path, data):
        payload = self.raw.with_name("fixture")
        payload.write_bytes(data)
        self.debugfs(f'write "{payload}" "{path}"', "-w")
        return int(self.debugfs(f'bmap "{path}" 0'))

    def stub(self, name, body):
        bin_dir = self.raw.with_name("bin")
        bin_dir.mkdir(exist_ok=True)
        executable = bin_dir / name
        executable.write_text("#!/bin/sh\n" + body + "\n")
        executable.chmod(0o755)
        return dict(ENV, PATH=f"{bin_dir}:{ENV['PATH']}")

    def test_clean_disk_passes(self):
        self.seal(check=True)
        result = self.run_inspector()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("scrub ok   searched", result.stdout)
        self.assertIn("scrub ok   the filesystem is clean", result.stdout)
        self.put("/fixture", b"ghp_" + b"A" * 36)
        result = self.run_inspector()
        self.assertEqual(result.returncode, 1)
        self.assertIn("scrub ok   searched", result.stdout)
        self.assertIn("scrub FAIL no GitHub token anywhere on the disk", result.stdout)

    def test_arm64_efi_layout_is_sealed_and_checked(self):
        self.raw = self.raw.with_name("arm.raw")
        self.make_disk(32, "arm64")
        self.assertNotEqual(self.seal().returncode, 0)
        self.seal("--architecture", "arm64", check=True)
        result = self.run_inspector("--architecture", "arm64")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("unexpected partition layout", self.run_inspector().stderr)

    def test_silent_discard_failure(self):
        self.put("/fixture", b"nonzero, no credential pattern")
        self.debugfs("rm /fixture", "-w")
        env = self.stub("e2fsck", "exit 0")
        result = self.seal(env=env, check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"free ext4 blocks contain nonzero data", result.stderr)

    def test_silent_journal_punch_failure(self):
        block = int(self.debugfs("bmap <8> 1"))
        with self.raw.open("r+b", buffering=0) as disk:
            disk.seek(OFFSET + block * BLOCK)
            disk.write(b"nonzero, no credential pattern")
        result = self.seal(env=self.stub("fallocate", "exit 0"), check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"ext4 journal data blocks contain nonzero data", result.stderr)

    def test_tokens_and_unlisted_private_key(self):
        self.put(
            "/usr/lib/fixture",
            PRIVATE_MARKER + b"ghp_" + b"A" * 36 + b"\nAKIA" + b"Z" * 16,
        )
        output = self.inspect()
        for secret in ("private key", "GitHub token", "AWS key"):
            self.assertIn(f"scrub FAIL no {secret} anywhere on the disk", output)

    def test_exact_packaged_key_exception(self):
        self.debugfs("mkdir /usr/lib/x86_64-linux-gnu", "-w")
        self.put(
            "/usr/lib/x86_64-linux-gnu/libgnutls.so.30.40.3",
            PRIVATE_MARKER + b"ghp_" + b"A" * 36,
        )
        output = self.inspect()
        self.assertIn("scrub FAIL no private key anywhere on the disk", output)
        self.assertIn("scrub FAIL no GitHub token anywhere on the disk", output)
        path = "/usr/lib/x86_64-linux-gnu/libgnutls.so.30.40.3"
        self.debugfs(f"rm {path}", "-w")
        self.put(path, b"substitute without a key marker")
        self.assertIn(
            "scrub FAIL the GnuTLS library matches the authenticated Debian package",
            self.inspect(),
        )

    def test_refuses_stale_gap_and_file_tail(self):
        block = self.put("/fixture", b"x")
        fresh = self.fresh_digest()
        for position in (96 * 512, OFFSET + block * BLOCK + 1):
            with self.subTest(position=position):
                with self.raw.open("r+b", buffering=0) as disk:
                    disk.seek(position)
                    disk.write(b"stale")
                result = self.seal(check=False, fresh=fresh)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(b"fresh disk digest", result.stderr)
                with self.raw.open("r+b", buffering=0) as disk:
                    disk.seek(position)
                    disk.write(bytes(5))

    def test_refuses_gap_even_when_its_digest_matches(self):
        with self.raw.open("r+b", buffering=0) as disk:
            disk.seek(96 * 512)
            disk.write(b"stale")
        result = self.seal(check=False)
        self.assertIn(b"nonzero data in an unpartitioned gap", result.stderr)

    def test_refuses_changed_boot_partition(self):
        with self.raw.open("r+b", buffering=0) as disk:
            disk.seek(2048 * 512)
            disk.write(b"stale")
        result = self.run_inspector()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("bytes outside ext4 differ from the fresh disk", result.stderr)

    def test_refuses_file_tail_changed_after_sealing(self):
        block = self.put("/fixture", b"x")
        self.seal(check=True)
        sealed = self.fresh_digest()
        with self.raw.open("r+b", buffering=0) as disk:
            disk.seek(OFFSET + block * BLOCK + 1)
            disk.write(b"stale")
        result = self.run_inspector(sealed=sealed)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sealed disk digest changed", result.stderr)

    def test_refuses_an_extra_partition_without_swap_signature(self):
        run(
            "sfdisk",
            "--append",
            self.raw,
            input=b"start=327680,size=7,type=0657FD6D-A4AB-43C4-84E5-0933C84B4F4F\n",
        )
        result = self.run_inspector()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unexpected partition layout", result.stderr)

    def test_refuses_empty_directory_output(self):
        debugfs = shutil.which("debugfs", path=ENV["PATH"])
        env = self.stub(
            "debugfs",
            f'''if [ "$2" = 'ls -p "/var/log"' ]; then exit 0; fi
exec "{debugfs}" "$@"''',
        )
        result = self.run_inspector(env=env)
        self.assertIn("invalid directory records for /var/log", result.stderr)

    def test_subprocess_timeouts(self):
        inspector = self.raw.with_name("inspect.py")
        original = (HERE / "zfs-vm-disk-inspect.py").read_text()
        debugfs = shutil.which("debugfs", path=ENV["PATH"])
        inspector.write_text(original.replace("timeout=15", "timeout=1"))
        result = self.run_inspector(
            env=self.stub("debugfs", "exec sleep 30"), script=inspector
        )
        self.assertIn("debugfs failed: TimeoutExpired", result.stderr)
        inspector.write_text(original.replace("monotonic() + 180", "monotonic() + 1"))
        result = self.seal(
            env=self.stub(
                "debugfs",
                f'if [ "$2" = dump_unused ]; then exec sleep 30; fi\nexec "{debugfs}" "$@"',
            ),
            script=inspector,
            check=False,
        )
        self.assertIn(b"timed out reading ext4 free blocks", result.stderr)

    def test_checked_metadata_from_ext4(self):
        status = self.raw.with_name("status")
        records = {f"fixture-{n}": "1.0" for n in range(201)}
        # THE GUEST INSTALLS NO DKMS AND NO HEADERS: the host's container
        # builds the module into zfs-modules-<release>, and the guest installs
        # that package beside zfsutils-linux (run-profiles/prepare-zfs.sh).
        records.update(
            {
                "zfs-modules-6.12-fixture": "2.3.9-0+deb13u1",
                "zfsutils-linux": "2.3.9-0+deb13u1",
                "linux-image-6.12-fixture": "1.0",
            }
        )
        status.write_text(
            "".join(
                f"Package: {name}\nStatus: install ok installed\nArchitecture: amd64\nVersion: {version}\n\n"
                for name, version in records.items()
            )
        )
        self.debugfs(f'write "{status}" /var/lib/dpkg/status', "-w")
        self.put("/usr/share/doc/zfsutils-linux/copyright", b"CDDL")
        self.put("/usr/share/doc/linux-image-6.12-fixture/copyright", b"GPL")
        self.put("/usr/share/common-licenses/GPL-2", b"GNU GENERAL PUBLIC LICENSE")
        out = self.raw.with_name("metadata")
        out.mkdir()
        args = ("--metadata-dir", out, "--kernel-release", "6.12-fixture")
        result = self.run_inspector(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            len((out / "PACKAGES.tsv").read_text().splitlines()), len(records)
        )
        self.assertEqual((out / "LICENSE.linux.txt").read_bytes(), b"GPL")
        self.debugfs("rm /usr/share/doc/linux-image-6.12-fixture/copyright", "-w")
        self.put("/usr/share/doc/linux-image-6.12-fixture/copyright", b"substituted")
        result = self.run_inspector(*args)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid LICENSE.linux.txt", result.stderr)

    def test_publish_refuses_bad_bundle_before_login(self):
        logged_in = self.raw.with_name("logged-in")
        env = self.stub("oras", f'touch "{logged_in}"\nexit 1')
        env.update(BOX_SHA256="f" * 64, GHCR_TOKEN="fixture", GITHUB_ACTOR="fixture")
        result = subprocess.run(
            [
                "bash",
                HERE / "zfs-vm-disk-publish.sh",
                "push",
                self.raw.parent,
                CONTENT_KEY,
                "f" * 64,
            ],
            cwd=HERE.parent,
            env=env,
            capture_output=True,
            check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"bundle: missing or invalid disk", result.stderr)
        self.assertFalse(logged_in.exists())

    def test_preflight_validates_every_layer_and_final_qcow2(self):
        bundle = self.raw.with_name("bundle")
        bundle.mkdir()
        layers = [
            "disk.qcow2",
            "SOURCES.md",
            "PACKAGES.tsv",
            "LICENSE.openzfs.txt",
            "LICENSE.linux.txt",
            "LICENSE.GPL-2.txt",
            "SCRUB.txt",
        ]
        for layer in layers:
            (bundle / layer).write_text(f"fixture {layer}")
        proof = hashlib.sha256((bundle / "disk.qcow2").read_bytes()).hexdigest()
        script = HERE / "zfs-vm-disk-bundle.py"
        manifest = (
            run("python3", "-I", script, "create", bundle, proof).decode().strip()
        )
        info = json.dumps({"virtual-size": 10 << 30, "format": "qcow2"})
        env = self.stub(
            "qemu-img",
            f"""case "$1" in
info) echo '{info}';;
check) exit 0;;
*) exit 1;;
esac""",
        )
        called = self.raw.with_name("oras-called")
        env.update(self.stub("oras", f'touch "{called}"\nexit 1'))
        env.update(GHCR_TOKEN="fixture", GITHUB_ACTOR="fixture")
        subprocess.run(
            ["python3", "-I", script, "verify", bundle, manifest], env=env, check=True
        )
        for name in (*layers, "chunks.json", "layers.json"):
            with self.subTest(name=name):
                path = bundle / name
                original = path.read_bytes()
                path.write_bytes(b"substituted")
                result = subprocess.run(
                    [
                        "bash",
                        HERE / "zfs-vm-disk-publish.sh",
                        "push",
                        bundle,
                        CONTENT_KEY,
                        manifest,
                    ],
                    cwd=HERE.parent,
                    env=env,
                    capture_output=True,
                    check=False,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(called.exists())
                path.write_bytes(original)
        self.stub(
            "qemu-img",
            """case "$1" in
info) echo '{"virtual-size":10737418240,"format":"qcow2","backing-filename":"unexpected"}';;
check) exit 0;;
esac""",
        )
        result = subprocess.run(
            [
                "bash",
                HERE / "zfs-vm-disk-publish.sh",
                "push",
                bundle,
                CONTENT_KEY,
                manifest,
            ],
            cwd=HERE.parent,
            env=env,
            capture_output=True,
            check=False,
        )
        self.assertIn(b"expected a standalone 10 GiB qcow2", result.stderr)
        self.assertFalse(called.exists())

    def test_live_paths(self):
        for path, data in (
            ("/etc/ssh/ssh_host_fixture_key", b""),
            ("/var/log/fixture", b"log"),
            ("/var/lib/dkms/zfs/v/kernel/x86_64/log/make.log", b"build log"),
            ("/var/lib/dkms/mok.pub", b""),
            ("/var/lib/cloud/fixture", b""),
            ("/swapfile", b""),
            ("/var/crash/fixture", b""),
        ):
            self.put(path, data)
        output = self.inspect()
        for check in (
            "no SSH host keys",
            "no log contents",
            "no DKMS log contents",
            "/var/lib/dkms: none of mok.key mok.pub",
            "no cloud-init state",
            "no swap files",
            "no crash dumps",
        ):
            with self.subTest(check=check):
                self.assertIn(f"scrub FAIL {check}", output)

    def test_filesystem_state(self):
        self.debugfs("set_super_value state 0", "-w")
        self.assertIn("scrub FAIL the filesystem is clean", self.inspect())

    def test_inspector_crash(self):
        env = self.stub(
            "python3", "ulimit -c 0\necho 'scrub ok   partial report'\nkill -s SEGV $$"
        )
        result = subprocess.run(
            [
                "bash",
                HERE / "zfs-vm-disk-trial.sh",
                "--inspect",
                self.raw.with_name("scrub.txt"),
                self.raw,
                MACHINE_ID,
                BUILDER_KEY,
            ],
            cwd=HERE.parent,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 139)
        self.assertIn("scrub ok   partial report", result.stdout)

    def test_swap_signature_without_a_swap_filename(self):
        self.put("/fixture", bytes(BLOCK - 10) + b"SWAPSPACE2")
        self.assertIn(
            "scrub FAIL no swap signature anywhere on the disk", self.inspect()
        )

    def test_each_known_host_key(self):
        known_hosts = self.raw.with_name("known_hosts")
        known_hosts.write_text(
            "".join(f"host ssh-ed25519 {key}\n" for key in HOST_KEYS)
        )
        for key in HOST_KEYS:
            with self.subTest(key=HOST_KEYS.index(key)):
                self.put("/fixture", key.encode())
                output = self.inspect("--known-hosts", known_hosts)
                self.assertIn("scrub FAIL no file holds the builder key", output)
                self.debugfs("rm /fixture", "-w")

    def test_debian_release_symlink(self):
        self.assertIn(
            "scrub ok   the root filesystem is readable and is Debian 13",
            self.inspect(),
        )
        self.debugfs("rm /etc/os-release", "-w")
        self.debugfs("symlink /etc/os-release ../usr/lib/missing", "-w")
        self.assertIn(
            "scrub FAIL the root filesystem is readable and is Debian 13",
            self.inspect(),
        )

    def test_deleted_data_and_journal(self):
        payload = self.raw.with_name("fixture")
        payload.write_bytes(
            PRIVATE_MARKER + BUILDER_KEY.encode() + b"\n" + MACHINE_ID.encode()
        )
        self.debugfs(f'write "{payload}" /fixture', "-w")
        self.assertIn(
            "scrub FAIL no private key anywhere on the disk ['inode ", self.inspect()
        )
        live_block = int(self.debugfs("bmap /fixture 0"))
        self.debugfs("rm /fixture", "-w")
        deleted = self.inspect()
        self.assertIn(
            "scrub FAIL no private key anywhere on the disk ['no file']", deleted
        )
        self.assertIn("scrub FAIL no raw leftovers of the builder key", deleted)
        self.assertIn("scrub FAIL no raw leftovers of the builder machine-id", deleted)

        journal_block = int(self.debugfs("bmap <8> 1"))
        with self.raw.open("r+b", buffering=0) as disk:
            disk.seek(OFFSET + journal_block * BLOCK)
            disk.write(payload.read_bytes())
        dirty = self.inspect()
        self.assertRegex(
            dirty, r"scrub FAIL no private key anywhere on the disk .*inode 8"
        )

        seal = self.seal(check=True)
        self.assertIn(b"zero_fill_bytes=0", seal.stdout)
        run("e2fsck", "-fn", f"{self.raw}?offset={OFFSET}")
        with self.raw.open("rb", buffering=0) as disk:
            for block in (live_block, journal_block):
                disk.seek(OFFSET + block * BLOCK)
                self.assertEqual(disk.read(BLOCK), bytes(BLOCK))
        clean = self.inspect()
        self.assertIn(
            "scrub ok   the root filesystem is readable and is Debian 13", clean
        )
        self.assertIn("scrub ok   no private key anywhere on the disk", clean)
        self.assertIn("scrub ok   no raw leftovers of the builder key", clean)
        self.assertIn("scrub ok   no raw leftovers of the builder machine-id", clean)

    def test_refuses_pending_journal(self):
        journal_start = OFFSET + BLOCK * int(self.debugfs("bmap <8> 0"))
        with self.raw.open("r+b", buffering=0) as disk:
            disk.seek(journal_start + 28)
            disk.write((1).to_bytes(4, "big"))
        result = self.seal(check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"seal: expected a clean JBD2 journal", result.stderr)


class ProfilePinTest(unittest.TestCase):
    def test_publisher_pin_is_accepted_by_the_consumer(self):
        from runpy import run_path

        selected = run_path(str(HERE.parent / "scripts/published-disk.py"))["selected"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "guest-disks").symlink_to(HERE.parent / "guest-disks")
            (root / "guest").symlink_to(HERE.parent / "guest")
            pins = root / "run-profiles"
            digest = "sha256:" + "f" * 64
            for architecture, guest_arch in (("amd64", "x86_64"), ("arm64", "aarch64")):
                with self.subTest(architecture=architecture):
                    subprocess.run(
                        ["bash", HERE / "zfs-vm-disk-publish.sh", "pin", pins, digest],
                        cwd=HERE.parent, env=dict(ENV, DISK_ARCH=architecture),
                        check=True, capture_output=True,
                    )
                    pin = pins / f"zfs-disk-{guest_arch}.json"
                    profile = run(
                        "ruby", HERE.parent / "scripts/run-profile.rb", "resolve",
                        HERE.parent / "run-profiles/zfs.toml", guest_arch,
                    )
                    fingerprint = dict(line.split(b"\t", 1) for line in profile.splitlines())[b"fingerprint"].decode()
                    self.assertEqual(selected(pin, "debian-13", guest_arch, fingerprint, "10G")["manifest_digest"], digest)
                    self.assertIsNone(selected(pin, "debian-13", guest_arch, fingerprint, "9G"))


class RegistryTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.bundle = self.root / "bundle"
        self.bundle.mkdir()
        media = {
            "disk.qcow2": "application/vnd.antimatter-studios.qcow2",
            "chunks.json": "application/vnd.antimatter-studios.chunk-map.v1+json",
            "SOURCES.md": "text/markdown",
            "PACKAGES.tsv": "text/tab-separated-values",
            "LICENSE.openzfs.txt": "text/plain",
            "LICENSE.linux.txt": "text/plain",
            "LICENSE.GPL-2.txt": "text/plain",
            "SCRUB.txt": "text/plain",
        }
        disk = b"fixture disk"
        chunks = json.dumps({"disk_sha256": hashlib.sha256(disk).hexdigest()}).encode()
        inventory, layers = {}, []
        blobs = self.root / "blobs"
        blobs.mkdir()
        for name, kind in media.items():
            data = {"disk.qcow2": disk, "chunks.json": chunks}.get(name, name.encode())
            digest = hashlib.sha256(data).hexdigest()
            (blobs / digest).write_bytes(data)
            inventory[name] = {"sha256": digest, "size": len(data)}
            layers.append(
                {
                    "digest": f"sha256:{digest}",
                    "size": len(data),
                    "mediaType": kind,
                    "annotations": {"org.opencontainers.image.title": name},
                }
            )
        config_digest = hashlib.sha256(b"{}").hexdigest()
        (blobs / config_digest).write_bytes(b"{}")
        (self.bundle / "layers.json").write_text(json.dumps(inventory))
        (self.root / "manifest").write_text(
            json.dumps(
                {
                    "schemaVersion": 2,
                    "artifactType": "application/vnd.antimatter-studios.vm-disk.v1",
                    "annotations": {
                        "org.opencontainers.image.source": "https://github.com/fixture/repo"
                    },
                    "config": {"digest": f"sha256:{config_digest}", "size": 2},
                    "layers": layers,
                }
            )
        )
        self.final = self.root / "final"
        self.env = dict(
            ENV,
            PATH=f"{self.root}:{ENV['PATH']}",
            FIXTURE=str(self.root),
            GITHUB_OUTPUT=str(self.root / "outputs"),
            DISK_ARCH="arm64",
            GHCR_TOKEN="fixture",
            GITHUB_ACTOR="fixture",
            GITHUB_SERVER_URL="https://github.com",
            GITHUB_REPOSITORY="fixture/repo",
            GITHUB_SHA="f" * 40,
            RUNNER_TEMP=str(self.root),
        )
        self.stub("python3", "#!/bin/sh\nexit 0\n")
        self.stub(
            "oras",
            """#!/usr/bin/python3
import os, sys
from pathlib import Path
root = Path(os.environ["FIXTURE"])
args = sys.argv[1:]
if args[0] == "resolve":
    sys.exit(1)
if args[0] == "push":
    if "--export-manifest" in args:
        at = args.index("--export-manifest")
        assert ":" not in args[at + 2]
        Path(args[at + 1]).write_bytes((root / "manifest").read_bytes())
        (root / "staged").touch()
    else:
        (root / "final").touch()
elif args[0] == "tag":
    (root / "final").touch()
""",
        )
        self.stub(
            "curl",
            """#!/usr/bin/python3
import hashlib, os, sys
from pathlib import Path
root = Path(os.environ["FIXTURE"])
args = sys.argv[1:]
url = args[-1]
mode = os.environ["MODE"]
if "/token?" in url:
    print('{"token":"fixture"}')
elif "PUT" in args:
    assert (root / "staged").exists()
    assert "If-None-Match: *" in args
    assert {p.name for p in (root / "blobs").iterdir()} == set((root / "reads").read_text().splitlines())
    assert Path(args[args.index("--data-binary") + 1][1:]).read_bytes() == (root / "manifest").read_bytes()
    (root / "final").touch()
    print("201", end="")
elif "/manifests/" in url and "/manifests/sha256:" not in url:
    if mode == "timeout":
        sys.exit(28)
    code = {"auth": "403", "server": "503"}.get(mode, "404")
    response = Path(args[args.index("-o") + 1])
    if (root / "final").exists() and mode == "wrong-tag":
        response.write_bytes(b"{}")
        code = "200"
    elif ((root / "final").exists() or mode.startswith("existing")
          or (mode == "raced" and (root / "staged").exists())):
        response.write_bytes((root / "manifest").read_bytes())
        code = "200"
    else:
        body = '{"errors":[{"code":"MANIFEST_UNKNOWN"}]}' if mode != "ambiguous" else "{}"
        response.write_text(body)
    print(code, end="")
elif "/manifests/sha256:" in url:
    if mode == "manifest":
        sys.exit(22)
    data = (root / "manifest").read_bytes()
    assert url.endswith("sha256:" + hashlib.sha256(data).hexdigest())
    Path(args[args.index("-o") + 1]).write_bytes(data)
    print("200", end="")
elif "/blobs/sha256:" in url:
    digest = url.rsplit(":", 1)[1]
    with (root / "reads").open("a") as log:
        print(digest, file=log)
    if mode in ("readback", "existing-corrupt"):
        sys.stdout.buffer.write(b"corrupt")
    else:
        sys.stdout.buffer.write((root / "blobs" / digest).read_bytes())
else:
    sys.exit(1)
""",
        )

    def stub(self, name, content):
        path = self.root / name
        path.write_text(content)
        path.chmod(0o755)

    def publisher_key(self):
        subprocess.run(
            ["bash", HERE / "zfs-vm-disk-publish.sh", "pin", self.root, "sha256:" + "f" * 64],
            cwd=HERE.parent, env=self.env, check=True, capture_output=True,
        )
        return json.loads((self.root / "zfs-disk-aarch64.json").read_text())["publisher_content_key"]

    def publish(self, mode, action="push"):
        return subprocess.run(
            [
                "bash",
                HERE / "zfs-vm-disk-publish.sh",
                action,
                self.bundle,
                self.publisher_key(),
                "f" * 64,
            ],
            cwd=HERE.parent,
            env=dict(self.env, MODE=mode),
            capture_output=True,
            check=False,
        )

    def test_registry_failures_leave_no_final_tag(self):
        for mode in ("timeout", "auth", "server", "ambiguous", "manifest", "readback"):
            with self.subTest(mode=mode):
                (self.root / "staged").unlink(missing_ok=True)
                result = self.publish(mode)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.final.exists())
                self.assertEqual(
                    (self.root / "staged").exists(), mode in ("manifest", "readback")
                )
                if mode == "readback":
                    self.assertIn(b"failed digest verification", result.stderr)

    def test_promotes_only_checked_manifest(self):
        result = self.publish("success")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.final.exists())
        pin = json.loads((self.bundle / "zfs-disk-aarch64.json").read_text())
        self.assertEqual(pin["architecture"], "aarch64")
        self.assertEqual(pin["manifest_digest"], "sha256:" + hashlib.sha256(
            (self.root / "manifest").read_bytes()
        ).hexdigest())
        self.assertEqual(pin["publisher_content_key"], self.publisher_key())
        self.assertTrue(pin["publisher_content_key"].startswith("arm64-box"))

    def test_promotion_must_resolve_to_the_verified_digest(self):
        result = self.publish("wrong-tag")
        self.assertTrue(self.final.exists())
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"does not resolve to the verified digest", result.stderr)
        self.assertFalse((self.root / "zfs-vm-disk-published.txt").exists())

    def test_existing_tag_appearing_before_promotion_is_verified_and_kept(self):
        result = self.publish("raced")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(b"verified existing", result.stdout)
        self.assertTrue((self.root / "staged").exists())
        self.assertFalse(self.final.exists())

    def test_existing_tag_must_pass_readback_in_read_only_job(self):
        result = self.publish("existing-corrupt", "key")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "outputs").exists())
        result = self.publish("existing", "key")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("exists=true", (self.root / "outputs").read_text())
        self.assertFalse((self.root / "staged").exists())
        self.assertFalse(self.final.exists())


if __name__ == "__main__":
    unittest.main()
