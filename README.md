# fs-linux-test-harness

> Reusable Linux-VM test harness for filesystem driver projects. Provides the environment (one shared guest per run profile, its lifecycle, shared directories, command execution); each driver repo supplies its own tests and installs its own tooling.

[![CI](https://github.com/antimatter-studios/fs-linux-test-harness/actions/workflows/ci.yml/badge.svg)](https://github.com/antimatter-studios/fs-linux-test-harness/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](./LICENSE)
[![Release: v0.17.0](https://img.shields.io/badge/release-v0.17.0-blue.svg)](./CHANGELOG.md)

## What is this

A filesystem driver is only as trustworthy as the thing it is checked
against. For a Linux filesystem that is the real kernel and the real
tools (`mkfs`, `fsck`, the in-kernel driver), which a Mac cannot run and
a Linux laptop should not run as root against test images. This harness
gives a driver repository a disposable Debian VM to run them in, and
takes care of everything around it:

- booting the VM with QEMU,
- running the repository's own setup script inside it to install its tooling,
- running commands as root in the guest and handing back their output and exit status,
- a directory shared between host and guest for images and results,
- **one guest, shared by every consumer on the host**, with a check of the host's memory before every boot,
- making sure a VM that nobody is using does not stay up.

It knows nothing about any filesystem. Everything filesystem-specific
lives in the consumer's config and scripts.

## The contract

| | The filesystem driver repo (consumer) | The harness |
| --- | --- | --- |
| **Owns** | Its tests: fixture recipes, checks, what "correct" means. | The generic environment only: the shared guest and its lifecycle (up / run / put / share / down / status / reap / hold / destroy), the shared directory, running commands and collecting results. |
| **Tooling** | Declares **and installs** the tools it needs (e.g. `xfsprogs`, `e2fsprogs`, `btrfs-progs`) in its setup script, run inside the VM. | Installs nothing filesystem-specific. `tests/generic.sh` fails the build if a filesystem or its tooling is named in `scripts/`, `guest/` or the chore files. |
| **Interface** | `fs-linux-test-harness.toml` plus its own scripts. | One command shape for every filesystem: `chore vm:<task>` (or `scripts/vm.sh <command>`). |

**Tests never skip because a tool is missing.** A tool a test needs is
installed by the consumer's setup script, and the VM is how the host gets
what it cannot run itself. A skipped check reads exactly like a passing
one, which is how an oracle goes unnoticed running against nothing.

## At a glance

| Path | What lives there |
| --- | --- |
| `vm.chores.yml` | The consumer-facing chore tasks. Consumers include it; see [Quickstart](#quickstart). |
| `chores.yml` | The harness's own tasks: `check`, `smoke`, `host:check`. |
| `scripts/vm.sh` | The single entry point: every lifecycle command. |
| `scripts/vm-session.sh` | A session: `vm.sh session <command...>` runs a command inside one, and a script that sources it becomes one. It is one run on the shared guest, ended when the command ends, however it ends; the guest stays up for the next run. |
| `scripts/host-tools.sh` | Checks the host and prints exactly what to install. |
| `scripts/ci-setup-linux.sh` | Sets a hosted x86_64 Linux CI runner up to boot the VM (KVM access and QEMU), for the harness's CI and every consumer's. |
| `.github/actions/install-virtiofsd` | Installs upstream virtiofsd's x86_64 Linux release build, pinned by SHA-256, and names it in `FLTH_VIRTIOFSD`. Every Linux CI job runs it before `ci-setup-linux.sh` (#274). |
| `scripts/lib/` | `config.sh` (the TOML reader), `engine.sh` (the engine interface), `engine-qemu.sh` (its QEMU implementation), `engine-common.sh` (shared engine work), `common.sh` (paths). |
| `guest/` | The guest-side `apt-ready.sh`, `deadline.sh`, `disk-tmp.sh` and other provisioning scripts. |
| `examples/minimal/` | The smallest consumer: config, setup script, `chores.yml`. |
| `tests/` | VM-free unit tests, `smoke.sh` (the real-VM end-to-end test), and `smoke-consumer/`, a realistic consumer CI boots on every pull request. |

## Quickstart

In a filesystem driver repository:

**1. Check the harness out as a sibling and follow the `latest` tag.**
The consumer's `siblings` task moves the sibling checkout to that ref.
Use an explicit `vX.Y.Z` tag to reproduce an older run.

```yaml
# chores.yml
vars:
  LINUX_HARNESS_REF: latest
# ... and add to the siblings task's list:
#   fs-linux-test-harness https://github.com/antimatter-studios/fs-linux-test-harness.git '{{.LINUX_HARNESS_REF}}'
```

For an existing checkout, the `siblings` task must fetch the moving tag
before comparing it with `HEAD`.

```sh
git -C ../fs-linux-test-harness fetch origin +refs/tags/latest:refs/tags/latest
```

**2. Include the VM tasks, install the reaper, and run the tests inside a session.**

```yaml
includes:
  vm:
    taskfile: ../fs-linux-test-harness/vm.chores.yml   # no `dir:` — see vm.chores.yml

lifecycle:
  after_all:
    - ../fs-linux-test-harness/scripts/vm.sh reap

tasks:
  test:
    cmds:
      - ../fs-linux-test-harness/scripts/vm.sh session cargo test
```

`vm.sh session <command...>` runs the command inside a **session**: one run on
the shared guest, which is cleaned up and taken off the guest's list of users
when the command ends — passed, failed or killed — and run any way at all, not
only through chore. The guest stays up for the next run. Put it in the script your tiers run (`scripts/test.sh`) rather
than in each task, so a run by hand gets it too. See [rule 2](#talking-to-the-guest-from-a-test-process).

**3. Write `fs-linux-test-harness.toml` and a setup script.**

```toml
[project]
name = "rust-fs-myfs"

[setup]
script = "scripts/vm-setup.sh"   # runs as root INSIDE the VM
```

```bash
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq xfsprogs      # whatever this repository's tests need
```

Nothing holds the package manager when it runs: every boot first runs
`guest/apt-ready.sh`, which disables the macOS box's first-boot
dialog (`userconfig.service`, which waits for a keyboard and holds the dpkg
lock). On every box it also disables, stops and persistently masks
`unattended-upgrades.service`, `apt-daily.timer`, `apt-daily-upgrade.timer`,
`apt-daily.service` and `apt-daily-upgrade.service`. Automatic updates cannot
restart during a test and compete for its memory or package-manager locks;
absent units are handled quietly. It then waits up to five minutes for
anything still holding the lock and
fails the boot, naming the lock and the process, if it is still held. Once
the locks are free it runs `dpkg --configure -a`, finishing any transaction
an earlier boot was stopped in the middle of, so a setup script never meets
"dpkg was interrupted" and needs no recovery of its own.

Every guest command, including consumer setup, VM-profile preparation and
`vm:guest-test`, exports `FLTH_BUILD_JOBS` and maps the same limit to
`CARGO_BUILD_JOBS` for Cargo consumers. The default comes from the host's
resource profile. Set `[vm] build_jobs` for a consumer-specific default, or
`FLTH_BUILD_JOBS` on the host for an invocation-wide override. A host
`CARGO_BUILD_JOBS` still overrides the config too, below `FLTH_BUILD_JOBS`. The value is
per call, so consumers sharing a guest keep their own build limits. Commands
on the host are unchanged.

`FLTH_TEST_JOBS` controls how many tests run at once, both for the harness's own
test suites and for consumer tests in the guest, where it is mapped to
`RUST_TEST_THREADS`. The resource profile supplies the default; `[vm] test_jobs`
changes a consumer's default and the host's `FLTH_TEST_JOBS` overrides it.
Guest limits apply per command, not across consumers sharing the guest.
On self-hosted runners, select `FLTH_RESOURCE_PROFILE=low` and allow generous
job timeouts for serial builds and tests. Prefer limiting concurrency to
increasing guest memory or CPU allocation just to make a suite pass.
Within each run, `TMPDIR` names `/var/tmp/flth-tmp` on the guest disk; it is
private to that run and removed with it. Setup and VM-profile preparation use
the guest's disk-backed `/var/tmp` instead. A consumer may override `TMPDIR`
inside its own command. Both `/tmp` and `/var/tmp` in a run are already bound
from its disk-backed run root. Before the first test boot, the harness starts
the machine's base disk without an overlay, masks `tmp.mount`, and provides
disk-backed `/tmp` for the rest of that preparation boot. After verification
and a clean shutdown, disposable guests boot with `/tmp` on disk before any
provisioning; they refuse to continue if it is RAM-backed. This also applies
to machines made from a cached box. QEMU's shared box store is unchanged.
The operating system's `/run` and `/dev/shm`
mounts are unchanged; suites should use `TMPDIR`, not those RAM-backed mounts.
When a guest command fails, the harness prints matching kernel out-of-memory
messages recorded during that call. The guest is shared, so those messages may
belong to another concurrent run and do not by themselves identify the cause.

**4. Use it.**

```sh
chore vm:host:check                 # what this machine is missing, if anything
chore vm:run -- uname -a            # boots on first use, applies setup, runs as root
chore vm:put test.img               # prints /share/test.img
chore vm:run -- 'xfs_repair -n /share/test.img'
chore vm:down
```

A test binary calls the harness directly:
`../fs-linux-test-harness/scripts/vm.sh run "xfs_repair -n /share/test.img"`,
and the runner that starts it runs it through
`../fs-linux-test-harness/scripts/vm.sh session <command...>`. A shell
wrapper that boots the VM sources `../fs-linux-test-harness/scripts/vm-session.sh`
near its top instead; its run ends when it exits.

Nothing else is set up: every consumer on the host uses one shared guest, and each
run attaches its own tree to it while it runs ([One guest for every
consumer](#one-guest-for-every-consumer)).

Copy-ready versions of all of this are in [`examples/minimal/`](./examples/minimal/);
a consumer that really runs is in [`tests/smoke-consumer/`](./tests/smoke-consumer/).

## Consumer test contract

The harness is the environment; this is the shape of the TESTS a
filesystem driver repository builds on it. It is what
[rust-fs-ext4](https://github.com/antimatter-studios/rust-fs-ext4), the first
consumer, runs locally and in CI, written down so the other filesystem
repositories copy one template rather than inventing four.

### Where tests run

**Everything Linux runs in the guest.** Not "when the host lacks it" —
always. The oracle tools (the filesystem's own `mkfs`, `fsck`, debugger
and dump tools) on a workstation are whatever that machine happens to
have: a keg-only Homebrew formula on a Mac, a distribution build on
Linux, a different version per developer — and on a Mac they are not the
platform the images are for at all. An oracle whose answer depends on
which laptop asked is not an oracle. So the consumer's `[setup]` script
installs them IN THE GUEST, one version for everyone, and the tests reach
them through one helper that runs them there.

That gives three kinds of work, all in the same VM:

| Work | Why it is in the guest |
| --- | --- |
| **Tool oracles** — `fsck -n`, the debugger, the dump tools on an image | One version, one platform, the same answers on every machine. A developer's laptop installs none of them. |
| **Kernel oracles** — the real in-kernel driver reading back what the driver under test wrote, and images only the kernel can make | A loop mount needs root and a kernel that has the filesystem. It happens here and never on the host. |
| **The suite itself, when the host is not Linux** | We run the Linux tests on Linux. On a Linux host that is the host; on a Mac the harness mounts the repository in the guest and the suite is built and run there (`vm.sh guest-test`). |

**On a Linux host the test binaries still run natively** — the host IS
Linux — and only the tool and kernel oracles cross into the guest.

### Talking to the guest from a test process

A suite asks the guest a lot of small questions. Three rules keep that
cheap and safe:

1. **`vm.sh exec`, not `vm.sh run`, for a per-call path.** `run` boots the
   VM when it is down, which is right for a script and wrong inside a test
   binary. `exec` never boots: it checks the process table, runs the
   command, and fails naming `chore vm:up` when there is no VM.
2. **One boot per run, and the test runner owns it.** Bring the VM up
   once (the first call of the suite, or the task) and leave it; the
   harness keeps ONE multiplexed SSH connection alive, avoiding a fresh
   SSH handshake for every command. The script
   that runs the suite (`scripts/test.sh`, whatever every tier calls) runs
   it through `vm.sh session <command...>`, so the run is on the guest's
   list of users while it lasts and is cleaned up when it ends, however it
   ends:

   ```sh
   exec "$repo/../fs-linux-test-harness/scripts/vm.sh" session cargo test "$@"
   ```

   **Do not leave it to the reaper.** The guest is shared with every other
   consumer on the host, and `chore vm:down` stops it only when nobody is on
   that list: a run outside a session is on it only for each single call, so
   the guest can be stopped between two of them. The reaper is the net for a
   run that never reached the runner (a bare `cargo test`), not the plan.

   The runner decides where a session makes sense, so the consumer does not
   have to: in the guest (`FLTH_GUEST=1`) and on a host that cannot run the
   VM (`host-tools.sh --quiet` fails — a CI runner without KVM) it runs the
   command as it is, and asks the engine nothing. The guest stays up when the
   run ends, for the next run of this consumer or another; `chore vm:up` also
   holds it, which cancels its idle deadline.
3. **Nothing is copied.** The consumer repository is mounted in the guest
   (`/repo`), so a file the test wrote under the checkout is already
   there; the shared directory (`/share`) is for what a run hands across.
   A test that keeps its scratch files inside the repository can pass the
   guest the same absolute path it used on the host — rust-fs-ext4
   symlinks the host's own path to `/repo` in the guest and passes
   arguments through unchanged. That is for reading what the test wrote:
   a tool that works on an IMAGE may need the guest's own disk instead
   (next section).

Batch where it matters: one guest call that mounts an image, walks it,
hashes every file and prints a report beats a hundred round trips asking
one question each.

### Where a tool works on an image

**The shares are not a disk.** `/share` and `/repo` are host directories
behind a server — virtiofsd on macOS, QEMU's 9p on Linux — and each one
refuses something a filesystem tool does to an image file:

| On | What fails | How it shows |
| --- | --- | --- |
| macOS (virtiofs), virtiofsd before 1.14.0 | any `O_DIRECT` open of a shared file — `xfs_repair`, `xfs_db`, `losetup --direct-io=on`, `dd iflag=direct` (#26) | `ENOTDIR` ("Not a directory"), whatever the image holds |
| macOS (virtiofs), virtiofsd port releases before 1.14.0.1 | a file hard-linked and then removed under its first name cannot be opened under its new name for a moment, and one whose first name another file was renamed over opens that other file (#162) | `ENOENT` on a file that is there, `ls` listing it soon after; or the other file's data |
| Linux (9p) | `mmap` of a shared file is unreliable | a tool killed by `SIGSEGV`, exit 139 (seen on CI's x86_64 guest) |
| Linux (9p), `/repo` | setting ownership (`chown`, a tool restoring recorded uids): `security_model=none` cannot | `Operation not permitted` |

The macOS rows are defects in the host's virtiofsd, not in the guest:
before 1.14.0 it decoded an arm64 guest's open flags with x86_64 values,
and arm64's `O_DIRECT` is x86_64's `O_DIRECTORY`, so the host opened the
image as a directory (christhomas/virtiofsd#3). virtiofsd v1.14.0 decodes
them with the guest's own values, and `chore vm:host:check` refuses an
older one. In the six Apple Silicon smoke runs recorded on 2026-11-03
with virtiofsd 1.14.0 during #84 and #86, both `O_DIRECT` checks passed
(#89). The hard-link row is the port's too: it reopened a file through
the name it was first opened by (christhomas/virtiofsd#9). Port release
1.14.0.1 finds the file by its identity instead. Its `--version` still
prints upstream's 1.14.0, so `chore vm:host:check` reads the release from
`virtiofsd --port-version`, which builds from 1.14.0.2 print, and refuses
a build without it (#276). CI here never sees either defect: CI's guest is
x86_64 and shares over 9p.

Each of these reads as a verdict on the image rather than on where it
was kept. So **a tool that works on an image works on the guest's own disk**:
copy the image (or the source tree) to `/var/tmp`, run the tool there, and
copy only the finished artefact back to `/share`. Each run also binds `/tmp`
to its own disk-backed directory. A tool that only reads its
image with buffered I/O works on the shares, but a suite that copies does
not have to know which of its tools those are.

**The guest's own disk may stop one file at 2 TiB.** A run's `/var/tmp` is on
the guest's root disk, and where the box formats that disk as ext4 without
`huge_file`, a file cannot pass 2 TiB: `truncate -s 2T` there fails with
`File too large` (`EFBIG`), sparse or not. #219 found this on the macOS
(arm64) Debian 12 guest. The x86_64 Debian 12 and 13 guests that CI boots
have `huge_file` and take a 3 TiB sparse file (`chore smoke`, 2026-11-15).
The disk is the box's and every boot is disposable, so the harness does not
reformat it. A suite that makes a larger image, such as a sparse format-maximum
volume, can use a disk-backed filesystem formatted with `huge_file`, mounted
in the run's private mount namespace. For example:

```sh
truncate -s 1G /var/tmp/scratch.img
mkfs.ext4 -F -b 4096 -O huge_file /var/tmp/scratch.img
mkdir -p /var/tmp/big && mount -o loop /var/tmp/scratch.img /var/tmp/big
truncate -s 3T /var/tmp/big/volume.img
# After use: umount /var/tmp/big; rm -f /var/tmp/scratch.img
```

Size the scratch filesystem for the data actually written, not the sparse
image's apparent length. `chore smoke` checks both halves on every guest it
boots: that the root's own feature list agrees with what a 3 TiB sparse file
does there, and that one fits on a disk-backed filesystem mounted in a run.

The smoke consumer does exactly this (`tests/smoke-consumer/guest-suite.sh`),
and `tests/guest-scratch.sh` fails the build if any of its guest-side
scripts points an image tool at the share or the repository mount.
`chore smoke` opens a file on each share with `O_DIRECT`, which is the
end-to-end check of the virtiofsd fix on a Mac.

Every command the harness runs in the guest has **`FLTH_GUEST=1`** in its
environment. A test helper that would otherwise ask the harness to run a
tool for it can see that it is already inside, and run the tool directly
— the same rule (the tool runs in the guest), one less hop.

### Never skip

A test that needs a tool or a fixture **fails** when it is missing, and the
failure names the task that provides it. A test that printed "skip" and
returned reads exactly like one that passed, so an oracle suite on a
machine without its oracle reports green having checked nothing. Put the
lookups in one place (rust-fs-ext4: `fs_ext4_test_support::fixture` and
`oracle_tool`) so there is exactly one way to reach a fixture or a tool,
and nowhere to put an early return. The rule covers shell tests too: a
check written as `matches="$(rg ... || true)"` reports PASS when `rg` is not
installed, and rust-fs-ext4's did exactly that on every CI run while two
violations sat in the tree. Require the tool first, and have `chore tools`
install it.

### Output: quiet by default, `--verbose` on request

A task prints a **verdict**, not a transcript: a line per suite, a final
count, and the path of the file that holds everything else. The detail is
never thrown away — it is written to a log under the repository's own
scratch directory and named at the end — but a passing run does not put it
on the terminal.

| | Prints |
| --- | --- |
| **Pass** | one line per suite, a final `N passed` (or the count of comparisons an oracle made), and the log path |
| **Fail** | the verdict, the log path, the command's own status — and nothing else. `--tail N` or `OUTPUT_BUDGET_FAIL_TAIL=N` prints that many lines of the log for whoever is watching |
| **`--verbose` / `-v`, or `OUTPUT_BUDGET_VERBOSE=1`** | everything, streamed live: the VM booting, each guest command, every test name |
| **CI** | the quiet form, with the log uploaded as an artefact |

Two reasons, and the second is the one people forget. A run that prints
three thousand lines hides the twenty that matter, so a failure costs
minutes of scrolling. And every reader pays for that output — a person, a
CI log viewer, and an agent working on the repository, which re-reads its
whole transcript on each step and so pays for a verbose run many times
over. Quiet by default is not tidiness; it is what makes a failure
findable and a long session affordable.

**The wrapper that does this is `rust-fs-core`'s, not this repository's.**
`scripts/output-budget.sh` in `antimatter-studios/rust-fs-core` runs the
command, writes everything to a log, prints one line on success, prints the
verdict and the log path on failure, and **exits 65 when a run passed but
printed more than its budget** — a status you can tell apart from a failing
suite. `--verbose` (or `OUTPUT_BUDGET_VERBOSE=1`) streams as well, and does
not exempt a run from its budget.

This repository used to carry a copy of it, and that is exactly how the
family ended up with three divergent copies reached four different ways, each
one internally consistent and nothing comparing them
(antimatter-studios/rust-fs-core#153). There is one copy now, in core, and a
consumer resolves it at run time:

```sh
# in the consumer's scripts/tier.sh: ask where core is, verify what you
# found, and use it. Do not commit a copy.
core="$(cargo metadata --format-version 1 --locked \
        | jq -r '.packages[] | select(.name == "rust-fs-core") | .manifest_path')"
budget="$(dirname "$core")/scripts/output-budget.sh"
[ "$(bash "$budget" --version)" = 'rust-fs-core-output-budget 1' ] || exit 1

bash "$budget" \
    --log .test-logs/oracle.log --max-lines 120 --label 'test:oracle' \
    -- cargo test --test oracle_debugfs
```

The harness's job is the VM, not the wrapper. What it still asks of a
consumer is the *policy*: set the budget from a measured run, and raise it
deliberately when a suite grows — the same way the executed-test floors are
set. A budget nobody can breach measures nothing.

`--verbose` exists because watching matters sometimes: a VM that is slow to
boot, a suite that hangs, a guest command that needs seeing as it happens.
It is a flag on the task, not a different code path — the same run, more of
it shown.

### The tasks

Same names in every consumer:

| Task | What it does |
| --- | --- |
| `chore siblings` | Check the sibling repositories out at their pinned refs, the harness included (`../fs-linux-test-harness`). Refuses to move a dirty sibling. |
| `chore tools` | Install and verify what the HOST needs — which is NOT the oracle tools: they live in the guest, installed by the `[setup]` script. Typically the VM's own requirements (`vm:host:check`) plus anything a non-oracle host test needs. `--check` mode for the other tasks to fail early. |
| `chore fixtures` | Build every fixture image. Kernel work goes through the harness (`vm.sh run`, from a script that sources `vm-session.sh` so its run ends however the build ends); plain `mkfs`/debugger work happens on the host. Declares `sources`/`generates` so an unchanged recipe does not reboot a VM. Pins what makes a build vary (UUIDs, hash seeds) and says what still does. |
| `chore test:unit` | The tests that need no tool and no fixture. CI runs it on a runner with no fixtures, which is what proves the split. |
| `chore test:oracle` | The driver writes, independent tools read back IN THE GUEST: `fsck -n` for consistency **and** the filesystem's debugger for content and metadata (dump and compare, stat, extent maps, block ownership, the journal) — including a negative case that corrupts a data byte and shows the consistency checker passing while the content check fails, because that is the gap the second tool closes. |
| `chore test:kernel` | The driver writes, THE REAL KERNEL reads back: the image loop-mounted in the guest, and names, sizes, modes, xattrs, ACLs and content hashes compared against what was written — plus one reverse case (the kernel writes, the driver reads) and one deliberate corruption that must fail. |
| `chore test:vm` | The whole suite built and run INSIDE the guest (`vm.sh guest-test`), which is how a host that is not Linux runs a Linux suite at all. CI runs it on a KVM runner so the path cannot rot. |
| `chore test` | Everything, exactly as CI runs it: unit, a check that what the host provides is present (so a missing one fails once, not in every test), the oracles with their output captured (to the log, and echoed only under `--verbose`, so a pass is a verdict and a failure is an excerpt), the kernel oracles, the whole suite, the script tests. On a host that is not Linux it runs `test:vm` instead — the same suite, one Linux away. |
| `chore vm:*` | This harness's tasks, included from the sibling (see [Quickstart](#quickstart)). |

Include `vm.chores.yml` with `optional: true`: the harness is a sibling
that `chore siblings` itself checks out, so the file must load without it.
Guard the reaper the same way:

```yaml
includes:
  vm:
    taskfile: ../fs-linux-test-harness/vm.chores.yml
    optional: true
lifecycle:
  after_all:
    - '[ ! -x ../fs-linux-test-harness/scripts/vm.sh ] || ../fs-linux-test-harness/scripts/vm.sh reap'
```

### CI

Every job runs the tasks above, so a green local `chore test` and a green
pipeline are the same evidence:

| Job | Runs on | Steps |
| --- | --- | --- |
| `unit` | `ubuntu-24.04` | `chore siblings`, `chore test:unit`, with no fixtures present. |
| `fixtures` | `ubuntu-24.04` (x86_64, KVM) | `chore siblings`, `antimatter-studios/fs-linux-test-harness/.github/actions/install-virtiofsd@<LINUX_HARNESS_REF>` (upstream virtiofsd 1.14.0; see [CI and automated merging](#ci-and-automated-merging)), `../fs-linux-test-harness/scripts/ci-setup-linux.sh` (KVM access and QEMU), `chore fixtures`, upload the images as an artifact. |
| `test` | `ubuntu-24.04` (x86_64, KVM) | `chore siblings`, `install-virtiofsd`, `ci-setup-linux.sh`, download the fixtures, `chore lint`, `chore test`. Every oracle tool call and every kernel mount happens in the VM this job boots — and a step checks the tools are NOT installed on the runner, so a green run is evidence of that. |
| `test` (other architectures) | e.g. `ubuntu-24.04-arm` | GitHub's arm64 runners have no KVM, so no VM can run there: this job runs the tiers that need none (lint, the unit tier, the fixture-reading tests). The oracles read the same images on every architecture and are covered by the x86_64 job. |
| `suite-in-vm` | `ubuntu-24.04` (x86_64, KVM) | `chore test:vm`: the suite compiled and run inside the guest. It is the macOS path, exercised on every pull request so it cannot rot. |
| `ci-ok` | `ubuntu-latest`, `if: always()` | Needs every other job; fails if any failed, was cancelled **or was skipped**. |

`.github-guard` declares `required = ci-ok` and nothing else, so jobs can be
added, renamed or split without a branch-protection change. A consumer pins
the harness by tag, like every other sibling: `LINUX_HARNESS_REF` in its
`chores.yml`.

## Configuration: `fs-linux-test-harness.toml`

At the consumer repository's root. Found from the working directory or
any parent, or named by `FLTH_CONFIG`. It is a strict subset of TOML:
sections, `key = "string"` (no escapes), `key = 'literal'`, non-negative
integers and comments. **Anything else is an error, with the file and
line**: unknown sections and keys, duplicates and wrong types are refused
rather than ignored, because a typo silently ignored is a default nobody
chose.

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `[project] name` | string | **required** | Lowercase letters, digits and inner hyphens, at most 63. The name the shared guest lists this consumer's suites under, and the name of its setup stamp and its directories in the guest; keep names unique across projects. |
| `[setup] script` | string | **required** | Path relative to the repository. Run as root inside the shared guest when this consumer joins a boot, **only when it has changed** since it was last applied on that boot (a SHA-256 stamp in the guest), with stdin from `/dev/null` and `FLTH_PROJECT` and `FLTH_SHARE` set. It goes with the boot: the next boot runs it again. A failure fails `up` and leaves the guest running for inspection. `chore vm:provision` re-runs it regardless. |
| `[test] command` | string | none | Run by `chore vm:test` on the **host**, from the repository root, with the guest up, as a run of its own; extra arguments are appended. It reaches the guest through `FLTH_VM` (the path of `vm.sh`) and finds the share at `FLTH_SHARE_HOST`. The guest stays up afterwards. |
| `[test] guest_command` | string | none | Run by `chore vm:guest-test` **inside the guest**, from `/repo` (this repository, mounted there read-write), with arguments appended and `FLTH_GUEST=1` set. Output streams as it happens and its exit status is the task's. The harness knows nothing about what it is: the `[setup]` script installs whatever the guest needs to run it — a compiler, an interpreter, a package manager's worth of tools — and anything the run should leave behind goes in the share. |
| `[build] dockerfile` | string | none; **required in a `[build]` section** | **The chain: a container compiles, the guest tests what it compiled.** Path relative to the repository of the Dockerfile of the image the build runs in. `chore vm:build`, and `chore vm:guest-test` before it boots anything, build that image for the guest's architecture (the host's, run natively) once per recipe: its tag carries a SHA-256 of every file in its build context, so an unchanged recipe is reused and a changed one is rebuilt, with no registry involved. An image of another architecture is refused. Needs Docker on the host; with none, or no daemon, the task fails and says so. There is no fallback to compiling in the guest. |
| `[build] context` | string | the Dockerfile's directory | A script, relative to the repository, run on the host from the repository root with one argument: an empty directory it fills with the image's build context. For a recipe whose files are not all in one directory. The Dockerfile is put at the context's root either way. |
| `[build] command` | string | none; **required in a `[build]` section** | Run in a fresh container of that image, as the image's user, with arguments appended. The repository is mounted **read-only** at `/source/<project name>`, which is the working directory, and `/output` is an empty directory for what the guest is to run. The command sees `FLTH_BUILD=1`, `FLTH_PROJECT`, `FLTH_GUEST_ARCH` (`x86_64` or `aarch64`), `FLTH_BUILD_OUTPUT`, `FLTH_BUILD_SOURCE`, `FLTH_BUILD_CACHE` and `FLTH_BUILD_JOBS`. `FLTH_BUILD_CACHE` is `/cache`, a Docker volume of the project's and architecture's (`fs-linux-test-harness-<project>-<arch>-build-cache`) kept across builds, for a build directory that should not start from nothing each time; `docker volume rm` clears it. What it writes is the share's `build/` directory on the host, handed back to the host's user, and `/share/build` in the guest, where `[test] guest_command` finds it as `FLTH_BUILD_DIR`. A failed command fails the task with its status, and no guest is booted for it. |
| `[build] siblings` | string | none | Space-separated directory names beside the repository (`../<name>`), each mounted read-only at `/source/<name>`, so `../<name>` resolves in the container as it does on the host. |
| `[cache] size` | string | none | **Declares a cache that outlives a run**, e.g. `16G`. A directory of the shared guest's, mounted at `/cache` in every run of this consumer and kept across its runs for as long as the guest is up. It goes with the boot (#186), and the size is not enforced. For in-guest build state a run can rebuild but should not have to: point a toolchain's home or build directory under `/cache`. No `[cache]` section, no `/cache`. |
| `[share] dir` | string | `.vm-share` | Host side of the shared directory, relative to the repository (gitignore it). Always `/share` in the guest. |
| `[vm] build_jobs` | integer | resource profile | Guest build concurrency, exported as `FLTH_BUILD_JOBS` and mapped to `CARGO_BUILD_JOBS` for setup, VM-profile preparation, `run`, `exec` and `guest-test`. Positive, at most six digits. `FLTH_BUILD_JOBS`, then a host `CARGO_BUILD_JOBS`, overrides this config value. |
| `[vm] test_jobs` | integer | resource profile | Consumer test limit; host `FLTH_TEST_JOBS` overrides it. Positive, at most six digits. |
| *(no key)* | | | **The consumer repository itself is mounted at `/repo` in the guest, read-write, on every boot.** It is what makes `[test] guest_command` possible, and it means a file a test wrote under the checkout is already visible in the guest — nothing to copy. |
| `[vm] memory`, `[vm] cpus`, `[vm] disk`, `[vm] ssh_port`, `[vm] deadline_minutes` | | | **Read and validated, and not used.** They described the VM of its own a consumer had before the shared guest was the only one. The shared guest's size and deadline are the host's: `FLTH_SHARED_MEMORY`, `FLTH_SHARED_CPUS`, `FLTH_SHARED_DISK` and `FLTH_SHARED_DEADLINE` (see [Environment](#environment)). They may be removed from a consumer's config. |
| `[vm] guest` | string | `"debian-12"` | Which pinned guest boots: `"debian-11"` (kernel 5.10, x86_64 Linux hosts only, for research on kernels before 5.17), `"debian-12"` (kernel 6.1) or `"debian-13"` (kernel 6.12, xfsprogs 6.13). The harness pins each release's box and version; a consumer names the release, never a box. Each release is a shared guest of its own (`machines/shared-<guest>-disk-tmp/`). A consumer needing both runs a second config with its own `[project] name` through `FLTH_CONFIG`. `"debian-13"` is Linux hosts only: the macOS guest is Debian 12. |
| `[vm] profile` | string | none | A named VM environment from `run-profiles/<name>.toml`. The profile selects the base guest, pinned preparation script and optional exact kernel release and modules. Suites with identical resolved profiles share one VM. `FLTH_VM_PROFILE` overrides this key for an individual suite. See [Run profiles](#run-profiles). |

Paths may contain only letters, digits, `.`, `_`, `-` and `/`, must be
relative, and must not leave the repository.

## Chore tasks

### For consumers (`vm.chores.yml`, included as `vm`)

| Task | What it does |
| --- | --- |
| `chore vm:up` | Boot the shared guest if it is not up, apply this consumer's setup, and **hold** it: the guest deadline is cancelled, and it stays up until `vm:down`. |
| `chore vm:run -- <command>` | Run a command as root in the guest (booting if needed). Exit status and stdout/stderr are the guest command's. Operators like `&&` and `\|` belong to the guest. |
| `chore vm:exec -- <command>` | The same, in a VM that is ALREADY up — and it never boots one. The per-call path for a test process: no state probe beyond a process check, and one multiplexed SSH connection shared by every call. Smoke measures the complete call against calls without reuse. Fails naming `chore vm:up` when nothing is running. |
| `chore vm:put <file>` | Copy a file into the shared directory; print its guest path (`/share/<name>`). |
| `chore vm:share` | Print the host path of the shared directory. |
| `chore vm:test [-- args]` | Boot the shared guest if needed and run the `[test] command` on the HOST, as a run of its own. Its status is the command's; the guest stays up for the next run. |
| `chore vm:build [-- args]` | Run the `[build] command` in a container on the host and leave what it wrote in the share's `build/` directory. Needs Docker and no guest. |
| `chore vm:guest-test [-- args]` | The same for the `[test] guest_command`, run INSIDE the guest from `/repo`. For a suite whose host cannot run it. A consumer with a `[build]` section is built first (`vm:build`), and the guest is booted only for a build that succeeded. |
| `chore vm:session -- <command>` | Run a command on the HOST inside a session: one run on the shared guest, ended when the command ends — passed, failed or killed. What a consumer's test runner calls as `vm.sh session <command...>`; see [rule 2](#talking-to-the-guest-from-a-test-process). |
| `chore vm:provision` | Re-run this consumer's setup script, changed or not, in the running guest. The guest is not stopped for it. |
| `chore vm:reload` | Restart the shared guest in place, unless another suite is using it. |
| `chore vm:down` | Stop the shared guest and **confirm** it stopped, unless a suite is using it: then it says who and succeeds, leaving the guest up. Fails if the guest is still running or its state cannot be read. |
| `chore vm:status` | Exit 0 when the shared guest is running, 1 otherwise, and say which, and who is using it. |
| `chore vm:hold` | Mark the guest as deliberately running (its deadline stands down). |
| `chore vm:reap` | Stop a guest whose boot did not finish, and drop suites that have gone from the list. Meant for `lifecycle: after_all`. An idle shared guest is not a leak, and stays up. |
| `chore vm:destroy` | Delete the shared guest and its disk, unless a suite is using it. The box stays in QEMU's store, so the next boot does not download it again. |
| `chore vm:config` | Print the resolved config, the shared guest's machine, its QMP socket (`qmp=`), the run a call outside any session uses (`run.standing=`) and how many trees can be attached at once (`slots=`). |
| `chore vm:host:check` | Check the host; print the exact install command for anything missing. |

### For the harness itself (`chores.yml`)

| Task | What it does |
| --- | --- |
| `chore check` | The VM-free self-test: `bash -n`, shellcheck, every unit test. CI job `unit`. |
| `chore smoke` | Boot a real VM and drive every command through it (`tests/smoke.sh`). CI job `smoke-x86_64`. Set `FLTH_ACCELERATOR=tcg` to run it on x86_64 Linux without KVM. |
| `chore smoke:destroy` | Delete the smoke run's shared guest, which lives in a cache directory of its own. |
| `chore host:check` | Check this host. |

### Environment

| Variable | Default | Meaning |
| --- | --- | --- |
| `FLTH_CONFIG` | search upward | Path of the consumer's config. |
| `FLTH_RESOURCE_PROFILE` | selected from host | Resource preset: `high`, `medium` or `low`. Host detection selects `high` on macOS, `medium` on a Raspberry Pi, and `low` on GitHub Actions or other hosts. |
| `FLTH_BUILD_JOBS` | selected resource profile | Positive guest build limit, at most six digits. Overrides `[vm] build_jobs` and is exported into guest commands. |
| `FLTH_TEST_JOBS` | selected resource profile | Test limit described above; positive, at most six digits. |
| `CARGO_BUILD_JOBS` | none | Read on the host when `FLTH_BUILD_JOBS` is unset, and overrides `[vm] build_jobs` the same way. |
| `FLTH_TEST_MEMINFO` | `/proc/meminfo` on Linux | Explicit Linux host-memory fixture for stub-engine tests. It must contain a `MemAvailable:` field in KiB; missing or unreadable input refuses the boot. Leave unset for real host admission. |
| `FLTH_CACHE_DIR` | `${XDG_CACHE_HOME:-~/.cache}/fs-linux-test-harness` | Machines (`machines/shared-<guest>-disk-tmp/`) and firmware links. Must be the same for every consumer on the host, or each gets a guest of its own. |
| `FLTH_STATE_DIR` | `${XDG_STATE_HOME:-~/.local/state}/fs-linux-test-harness` | Sockets and QEMU's temporary directory, on a path short enough for a socket. |
| `FLTH_ENGINE` | `QEMU` | The engine that runs the VM: `QEMU`, or `qemu`, which runs `qemu-system-<guest arch>` without QEMU and boots only a run profile's published disk for now: an x86_64 guest on q35, an aarch64 guest on virt with UEFI (`FLTH_FIRMWARE_CODE` and `FLTH_FIRMWARE_VARS` name the firmware; AAVMF on Linux, Homebrew's edk2 on macOS), with KVM on Linux, HVF on macOS, or TCG. `FLTH_QEMU_ACCEL` (`kvm`, `hvf` or `tcg`) overrides its accelerator probe, and `FLTH_GUEST_ARCH` the guest's architecture under TCG. Its pid, SSH port and records are under `FLTH_STATE_DIR` (#355). |
| `FLTH_SHARED_SLOTS` | `32` | How many runs' trees can be attached to the shared guest at once: the free PCIe root ports it boots with, 1–64. A run past it is refused, naming the setting. |
| `FLTH_VIRTIOFSD` | `virtiofsd` on PATH, then `/usr/libexec/virtiofsd`, then `/usr/lib/qemu/virtiofsd` | The virtiofsd that serves a run's tree. On Linux it must be upstream's 1.14.0 or newer; `chore vm:host:check` refuses an older one (#274). On macOS it must print a port release of 1.14.0.1 or newer for `--port-version`; `chore vm:host:check` refuses one that does not (#276). |
| `FLTH_SHARED_MEMORY`, `FLTH_SHARED_CPUS`, `FLTH_SHARED_DISK` | selected resource profile | Shared guest memory, virtual CPU count and disk size. Explicit values override the selected resource profile. |
| `FLTH_HOST_MEMORY_LIMIT_MIB` | unset | Per-guest QEMU admission limit, a positive integer in MiB (at most six digits). Refuses estimates above the limit before boot. |
| `FLTH_HOST_MEMORY_WAIT_SECONDS` | `0` | How long a guest boot waits, checking every 30 s, for the memory it needs to become free before it is refused. On a shared CI node other jobs' guests finish and give theirs back. |
| `FLTH_HOST_MEMORY_RESERVE_MIB` | `2048`, or `1024` under a cgroup limit | Memory a guest boot leaves free for the host, in MiB. When a cgroup's memory limit is what caps the available figure (a container or CI runner pod running nothing else), the default is 1024 MiB. A boot is refused when the guest's RAM, TCG cache and QEMU overhead plus this do not fit in the available memory, which on Linux is capped by the cgroup's limit (a container or CI runner pod). |
| `FLTH_GUEST_ARCH` | the host's | `x86_64` or `aarch64`. With `FLTH_ACCELERATOR=tcg` it picks the emulated guest on any host (see [The VM](#the-vm)), so a runner without KVM can test a build for either architecture. `ci-setup-linux.sh` installs `qemu-system-arm` and `qemu-efi-aarch64` for `aarch64`. Without TCG, any other architecture than the host's is refused. |
| `FLTH_BUILD_PREBUILT` | unset | `1` makes `guest-test` skip the [build] step and test what is already in the share's `build/` directory, for a pipeline whose build job hands its output to a separate test job. An empty build directory fails. |
| `FLTH_ACCELERATOR` | KVM on Linux, HVF on Apple Silicon | Set to `tcg` on any host to use QEMU software emulation of the guest `FLTH_GUEST_ARCH` names. Export it for all VM commands, including `down` and `destroy`. |
| `FLTH_VM_MEM` | unset | QEMU TCG cache override in MiB. When unset, use `FLTH_TCG_TB_SIZE_MIB`. Set it to empty or `0` for QEMU automatic sizing, or to at least `128` to apply the guest RAM ratio below. |
| `FLTH_GUEST_MEM` | `FLTH_SHARED_MEMORY` or the resource profile | Guest RAM in whole MiB. With a configured `FLTH_VM_MEM` cap, guest RAM can be at most 75% of the cap, rounded down. If unset, the fallback is limited to that ceiling. Both settings take effect at boot. |
| `FLTH_TCG_TB_SIZE_MIB` | `128` | Translation cache cap in MiB (1–1024) for direct QEMU, QEMU TCG, and standalone launches using `scripts/qemu-tcg-accel.sh`. |
| `FLTH_SHARED_DEADLINE` | `480` | Minutes the shared guest stays up **with nothing asking anything of it**, unless held. Every `run` and `exec` re-arms it when the call starts and when it ends, so a suite of many calls is never cut off however long it runs; only a single call longer than this is. The setup call re-arms it too. The guest takes new logins until it powers off. Re-arming happens at most once in a sixth of this, and at most once a minute, so the poweroff can fall up to that much early. |
| `FLTH_SHARED_MIN_AVAILABLE` | `2048` | MiB of the shared guest's available memory below which a suite joining it is told the numbers and who is using it. At most a quarter of the guest's total memory counts, so a small guest is not warned for its size. |
| `FLTH_WATCHDOG` | on | `off` starts no [watchdog](#what-stops-a-vm) with a guest. |
| `FLTH_WATCHDOG_INTERVAL` | `60` | Seconds between the watchdog's looks at a guest. |
| `FLTH_WATCHDOG_WARN_SECS` | `300` | Seconds a process goes in uninterruptible sleep with no progress before it is warned of. |
| `FLTH_WATCHDOG_STUCK_SECS` | `1800` | The same, before the watchdog ends the guest. |
| `FLTH_WATCHDOG_SILENT_SECS` | `600` | Seconds a guest goes without answering before the watchdog ends it. |
| `FLTH_WATCHDOG_TREE_SECS` | `300` | Seconds a call in a run waits, with no progress, on a FUSE reply its run's virtiofsd does not send, while that connection has requests outstanding, before the watchdog ends the guest (#289). |
| `FLTH_WATCHDOG_LOW_PERCENT` | `5` | Memory or disk left, as a percentage, below which it warns. |
| `FLTH_SSH_PERSIST` | `3600` | Seconds the shared SSH connection to the guest stays open when idle. |
| `FLTH_GUEST` | set by the harness | `1` in every command the harness runs in the guest. Read it, never set it: it is how a program tells that it is already inside the test VM. |
| `FLTH_VM_PROFILE` | `[vm] profile`, or none | Select a named VM/kernel profile for this suite and its whole session. `FLTH_PROFILE` is removed; setting it fails with a migration message. |
| `FLTH_VM_PROFILE_DIR` | `<consumer>/run-profiles` | Host directory containing VM-profile manifests and their pinned preparation scripts; use one catalog across repositories if desired. `FLTH_PROFILE_DIR` is removed and fails with migration guidance. |
| `FLTH_FIRMWARE_CODE`, `FLTH_FIRMWARE_VARS` | `/usr/share/AAVMF/AAVMF_{CODE,VARS}.fd` | UEFI firmware for arm64 guests on a Linux host. |

## The VM

With a hardware accelerator, the default, the guest architecture matches the host:

| Host | Accelerator | Box | QEMU provider plugin | Firmware | Shared directory |
| --- | --- | --- | --- | --- | --- |
| macOS, Apple Silicon | HVF | `christhomas/QEMU-rpi-bookworm-arm64` | `the QEMU provider` + `the forwarder plugin` (forks that fix Mac-specific problems) | none (direct kernel boot) | virtiofs, attached per run |
| Linux aarch64 | KVM | `cloud-image/debian-12` (arm64), pinned | stock `the QEMU provider` | `FLTH_FIRMWARE_*` (Debian: AAVMF) | virtiofs, attached per run |
| Linux x86_64 | KVM | `cloud-image/debian-12` (amd64), pinned, q35 | stock `the QEMU provider` | none (SeaBIOS) | virtiofs, attached per run |

Linux Debian 11 (amd64 only) is pinned by checksum to the upstream `cloud-image/debian-11` box. Debian 12 and 13 boxes come from the [Debian VM disks release](https://github.com/antimatter-studios/fs-linux-test-harness/releases/tag/debian-vm-disks-20260914).
QEMU verifies their SHA-256 checksums against the catalog checked into `boxes/`.
The box name, version and architecture still identify the cached copy.
The [package source instructions](https://github.com/antimatter-studios/fs-linux-test-harness/releases/tag/debian-vm-disks-20260914#user-content-debian-package-sources)
show how to list the exact source versions in each disk and get them from Debian Snapshot.

`export FLTH_ACCELERATOR=tcg` selects software emulation on any of these hosts, and
then the host no longer chooses the guest: `FLTH_GUEST_ARCH` does, the host's
architecture by default. Every host boots the same Debian cloud box, provisioned,
attached and tested the same way; only the emulated CPU differs. The provider
plugins stay the host's. Each TCG guest has a machine directory of its own, ending
in `-tcg`, and in `-tcg-aarch64` or `-tcg-x86-64` for the architecture that is
not the host's (the name is the guest's hostname, which takes no underscore).

| `FLTH_GUEST_ARCH` | Box | Machine | CPU | Firmware |
| --- | --- | --- | --- | --- |
| `x86_64` | `cloud-image/debian-12` (amd64), pinned | `q35` | `max` | none (SeaBIOS) |
| `aarch64` | `cloud-image/debian-12` (arm64), pinned | `virt,highmem=on` | `max,pauth-impdef=on` | UEFI: Homebrew QEMU's `edk2-aarch64-code.fd` on a Mac (or `FLTH_QEMU_DIR`), `FLTH_FIRMWARE_*` on Linux |

**Apple Silicon smoke runs have been recorded.** The latest, on
2026-11-20 (#162, #164), ran `tests/smoke.sh` from `main` at e0458d2 with
the virtiofsd port release 1.14.0.1 (its `--version` prints 1.14.0),
`the forwarder plugin` 0.7.8, `the QEMU provider`
0.6.0, QEMU 10.2.2 and the guest kernel `6.1.0-42-cloud-arm64`. It passed
250 of 251 checks, among them both `O_DIRECT` checks and the hard-link
checks of #162. The one failure was the exec cost check tracked in #83
(295.1ms per call, not 20% faster than 365.8ms with a fresh SSH
connection). Earlier runs on 2026-11-03, with virtiofsd 1.14.0 and plugin
0.7.5 (#84, #86, #89), failed the same check in one run of three. This
records a working smoke path with those versions, not a promise that every
Mac smoke run passes: #83 still fails on some runs.

The Linux x86_64 row is proven by CI's smoke job on every pull request,
and the Linux aarch64 row by `chore smoke` on an arm64 host. The
`macos-host` workflow installs the host setup below on an Apple Silicon
runner and validates the box catalogue under the real forked provider, but
cannot boot: GitHub's macOS runners have no nested virtualisation, so no
HVF. The Mac boot evidence above comes from the recorded host runs, not
that workflow. With virtiofsd before 1.14.0, which
`chore vm:host:check` now refuses, a file on either virtiofs share cannot
be opened with `O_DIRECT` (#26; see "Where a tool works on an image").

**No host file events reach a macOS guest.** The forwarder plugin stays
enabled, because the macOS boot needs it, but the harness replaces its guest
receiver with one that exits, so `inotify` in the guest does not see the host's
changes to a share. The receiver up to notify-forwarder v1.1.0 writes into the
files an event names and truncates one it reads as empty, which can empty a file
the host has just written (#84). v1.2.1, from plugin 0.7.7, no longer writes data,
and the replacement stays for the reasons recorded in `box catalogue` (#87).
Measured on 2026-11-04 on an Apple Silicon host, in one guest:

| Receiver | Payloads the host wrote that ended wrong | Streams the guest wrote that read back wrong |
|---|---|---|
| v1.1.0 | 11 of 168 empty | 35 of 992 |
| v1.2.1, started after the shares are mounted | 0 of 168 | 0 of 992 |
| none | 0 of 168 | 0 of 992 |

**A macOS boot's forwarder processes end with it.** `vm.sh down` and `vm.sh
destroy` stop them, and so does the end of a session on a guest that powered
itself off (#82, #135). Plugin 0.7.7 runs one watcher per machine in place of two,
and stops it itself, or within about 15 seconds of its guest no longer answering.

**Why virtiofs on Linux too:** a run's tree is attached while the guest runs, and
QEMU has no way to add a 9p device's backend at runtime, only from its command line.
The stock provider has no virtiofs support of its own, so the harness starts
upstream's virtiofsd (1.14.0 or newer, #274) itself, unprivileged and with no sandbox, and attaches the
device through QMP (see [One guest for every consumer](#one-guest-for-every-consumer)).
The Linux aarch64 path is untested: its guest boots UEFI with ACPI, so it takes the
same `device_del` as x86_64.

**Where state lives:** there is one machine for each guest release,
`FLTH_CACHE_DIR/machines/shared-<guest>-disk-tmp/`, outside every repository; the
harness checkout is never written to. Every consumer on the host uses it
(see [One guest for every consumer](#one-guest-for-every-consumer)). Boxes
are shared in QEMU's own box store. Before upgrading from a version that uses
`machines/shared-<guest>/`, stop any held default guest with that version. The
first boot after upgrading prepares a separate disk and SSH key.

**Every run starts from the same disk.** The machine's prepared base disk
carries nobody's setup. Every test boot is **disposable**: QEMU opens the
disk read-only (`snapshot=on`) and sends every write to a temporary overlay
under `FLTH_STATE_DIR/tmp`, unlinked as soon as it is open, so it is gone
when the VM stops however it stops. A mount, a loop device, a half-finished
install or a full `/var/tmp` that one boot leaves behind cannot be seen by
the next. Within a boot, each run has its own `/tmp`, `/var/tmp` and `/mnt`
(below). Teardown inside a suite is a courtesy, not the guarantee: it does
not run when a test crashes halfway, which is when the state it would have
cleaned up is worst.

**What the guest deletes goes back to the host.** The overlay is on the
host's disk and grows with each block the guest touches. The drive takes
`discard=unmap` and the guest's root is remounted with `discard`
(`guest/online-discard.sh`), so a freed block leaves the overlay soon
after the guest's filesystem commits. Measured through QEMU's monitor on an Apple
Silicon host, after writing and deleting 1 GiB twice: 1.33 GiB of overlay before
this, 25.3 MiB after. On a KVM runner the overlay read up to 1802 MiB straight
after a `sync` and 11 MiB three seconds later, having written and deleted 14336
MiB by then. What a suite keeps is still on the host's disk, and a host with too little for it
pauses the guest; `vm.sh` then says so (below).

**What the guest writes waits in memory.** A disposable disk is thrown away, so
the guest does not hurry to write to it (`guest/late-writeback.sh`): a
changed page is written out after 10 minutes instead of 30 s, its root commits
every 10 minutes, and writing starts early when 30% of the available memory is
changed pages. A file deleted before that never reaches the host's drive. `fsync`,
`sync`, `O_SYNC` and `O_DIRECT` write at once, as before.

**`FLTH_DIRECT_OVERLAY=1` keeps those writes out of the host's page cache (off
by default).** QEMU's own `snapshot=on` overlay is an ordinary buffered file, so
every block the guest writes also sits in the host's page cache, charged to the
memory cgroup that started the boot. With `FLTH_DIRECT_OVERLAY=1` a disposable
boot starts QEMU through `scripts/qemu-boot-overlay.sh`, which gives each disk a
per-boot qcow2 overlay backed by it, made beside it in the machine's directory,
attached with `discard=unmap,detect-zeroes=unmap,cache=none` (O_DIRECT) and
unlinked once QEMU has daemonized; a boot that fails first removes it too. On an
xfs suite's CI job the job's cgroup peak fell from the 4 GiB ceiling to 0.98 GiB,
and its host file cache from 2191 MiB to 25 MiB. A provisioning boot is not
affected. The overlay's filesystem must take O_DIRECT: not tmpfs.

Each consumer's setup script runs when it joins a boot, on that boot, and
goes with it: after the guest stops, each consumer's setup runs again when
it next joins. Install what every run needs in the setup script; put what
should outlive the guest on the share or in the repository mount, both of
which live on the host. A declared cache (`[cache] size`) is a directory of
the guest's and lasts as long as the guest does.

**A kernel the setup script installs is never run.** The shared guest does not
restart for one consumer's setup, so a setup that installs a kernel the guest
is not running fails that consumer's join, naming both kernels (#157, #207).
Every boot runs each setup again, so the refusal is kept beside the machine for
that setup's bytes: on a later boot the same setup is refused before it runs,
and says so, instead of spending its whole time to be refused after it. A
changed setup runs and is judged afresh. A consumer that needs another kernel
names it in a [run profile](#run-profiles), which prepares and boots that
kernel before any suite joins; that is the supported way to test on a kernel
the box does not ship.

**A failed boot keeps the guest's console.** The provider sends the
guest's serial console, where its kernel and init write, to a socket
nothing reads, so a boot that never answers SSH used to end with
QEMU's "Timed out while waiting for the machine to boot" and nothing
else. QEMU now also logs that console to
`machines/<project>/console.log`, afresh on every boot, on every host.
When a boot attempt fails, `up` saves its full console in the consumer's
`tmp/logs/` directory, where CI can collect it. Each retry prints the
attempt number, exit status, and saved log path on one line:

```text
[vm] boot failed (attempt 1 of 3, exit 1), retrying in 5s; console: <consumer>/tmp/logs/vm-boot-attempt-1.abc123.log
```

If the last attempt also fails, `up` prints the last 60 lines of its
console to stderr, each marked `[console]`.

**A box that cannot be fetched is not a failed boot.** No VM started, so
there is no console to read and the three attempts above do not apply.
When QEMU reports that the box catalog or the box's download failed with
a 5xx, a 408, 425 or 429, or no answer at all, `up` waits 30, 60 and then 120
seconds between tries, for 15 minutes at most. It then fails
naming the download or catalog and what it answered:

```text
vm: the box could not be fetched: the box download answered HTTP 503, and was still failing after 900s. No VM was started.
```

A checksum mismatch stops immediately and prints the expected and received
hashes. Any other 4xx is an answer waiting will not change, and takes the
ordinary boot retries.

### The engine interface

Everything the harness decides is written against a small interface
([`scripts/lib/engine.sh`](./scripts/lib/engine.sh)): `engine_prepare`,
`engine_identity`, `engine_state` (running / stopped / absent /
**unknown**), `engine_up`, `engine_down [--force]`, `engine_destroy`,
`engine_run`, `engine_copy`, `engine_alive`, `engine_console_log`,
`engine_box_failure`,
`engine_vm_status`, `engine_guest_answers`, `engine_overlay_dir`. QEMU is the only
implementation ([`engine-QEMU.sh`](./scripts/lib/engine-QEMU.sh)).
`FLTH_ENGINE=qemu` chooses [`engine-qemu.sh`](./scripts/lib/engine-qemu.sh) instead,
which runs `qemu-system-$(uname -m)` itself, with KVM or else TCG, and the same QEMU
command line QEMU built (#355). For now it boots only a run profile's published
disk on an x86_64 Linux host: the read-only base, under a qcow2 overlay for each boot
that is gone when QEMU exits, or kept with `--persist`. Neither engine boots beside a
guest the other one is running for the same machine: each reads it as `unknown`. Two properties an engine must keep: a state
it could not read is `unknown`, never `stopped`; and `engine_alive` is a
process check that costs milliseconds, because the reaper runs it on
every chore invocation.

The QEMU engine answers `running` from the process table (a QEMU
process naming this machine's disk) without calling QEMU, and runs
commands over plain `ssh` with QEMU's cached ssh settings — about a
second per `run`, against five to ten for `QEMU ssh` under bundler.

**One connection, reused.** The first command opens an SSH master
deliberately (`-M -N -f`, its own streams, socket under `FLTH_STATE_DIR`)
and later commands ride it. The master
is opened on purpose rather than grown out of the first command — a master
that inherits a command's stdout keeps it open for as long as it persists,
so a caller capturing the output of a one-second call would wait an hour
for end-of-file. It is closed before a boot and after a stop.

**The complete call is timed, not mistaken for SSH alone.** `tests/smoke.sh`
uses `tests/exec-cost.rb` and a monotonic clock to time ten ordinary `exec`
calls and ten with `ControlPath=none` and `ControlMaster=no`, interleaving
them in alternating order. Every command must succeed. The ordinary average
must be below 500 ms with hardware virtualization (KVM or HVF) or 5000 ms
under TCG (`FLTH_ACCELERATOR=tcg`), and at least 20% faster than the measured
calls without reuse; meeting the fixed budget alone does not establish reuse.

The TCG budget was raised from 1000 ms to 5000 ms by owner decision on
2026-12-29. Hosted arm64 TCG smoke runs measured 1032.1 ms and 3521.6 ms per
reused call on `macos-15` and `ubuntu-24.04-arm` respectively (forced fresh
SSH: 3167.3 ms and 9105.7 ms; reuse ratios 0.326 and 0.387), so the 1000 ms
budget failed despite valid reuse. The 5000 ms budget leaves 42% headroom
over the 3521.6 ms maximum; the native 500 ms budget and the 0.8 reuse ratio
are unchanged.

On an Apple M1 Max with a Debian 12 HVF guest on 2026-11-03, ten interleaved
calls per version averaged 456.3 ms before candidate-only process inspection
and 291.1 ms after it. The old 250 ms assertion failed even though SSH's
`mux_client_request_session` confirmed use of the master. The full
`ps -eo args=` scan alone measured 65.5 ms per call in a separate twenty-call
sample, before the shell copied and scanned its output. Loading the libraries,
then the configuration, then preparing the engine measured 9, 31 and 43 ms
cumulatively in a separate ten-call sample. Raw reused SSH measured 12–23 ms;
raw fresh SSH measured 108–141 ms across two ten-call samples.

The revised smoke check measured 366.3 ms against 522.0 ms with reuse disabled
and passed. Forcing fresh SSH in both modes measured 544.3 ms against 482.0 ms
and failed both the budget and reuse comparison. These are measurements of
that host under changing load, not universal SSH or wrapper latencies.

**Sockets live on a path the harness controls.** A Unix socket path is
limited to about 104 bytes. The ssh control socket is under
`FLTH_STATE_DIR/ssh/`, and on macOS `QEMU up` runs with `TMPDIR` set to
`FLTH_STATE_DIR/tmp`, where the QEMU provider creates its virtiofs sockets
— never the caller's `TMPDIR`, which may be a scratch directory deep inside
a checkout. If even that path is too long, the boot is refused with the
path and the length it would reach.

**Unused provider artifacts are reclaimed.** The macOS provider also puts
QEMU's named shared-memory file and virtiofs socket pidfiles in that directory.
The harness checks it before and after start, halt, and destroy, so the next
start also reclaims leftovers from an abrupt exit. Only recognized regular
files owned by the current user are eligible. A process naming an artifact,
an open file, or an unsuccessful process/open-file inspection keeps it.
Inspection uses `ps` and `lsof`; missing `lsof` retains files with a diagnostic,
never guesses that they are unused. A directory-wide advisory lock serializes
cleanup and startup until QEMU appears in the process table; the guest's boot
then proceeds without it.
This mitigates the provider leak tracked in
[the QEMU provider#9](https://github.com/antimatter-studios/the QEMU provider/issues/9);
it does not change the separate notify-forwarder lifecycle.

**A boot runs in a process group of its own.** What `QEMU up` leaves running
for the VM is outside the group of the command that booted it, as QEMU is. A
signal to a session ends the command's descendants and leaves a VM that stays up
with its shares; `vm.sh down` and `vm.sh destroy` stop those daemons. A signal or KILL that reaches
`vm.sh up` while the boot is still running stops the boot and what it started.

TERM, INT, and HUP sent to a bare `vm.sh up`, or its process group, also stop
an unfinished guest before `up` releases its boot lock and exits. This does not
need a session or a later harness call: an early guest has not yet armed its own
poweroff deadline. A boot that ignores the signal is killed after five seconds.
KILL cannot run that cleanup; the unfinished-boot marker still lets a later
session end, `reap`, `up`, or `run` deal with the guest it left.

**A boot that did not finish is not a VM to keep.** QEMU starts early in a boot
and the shares are mounted late, so a boot stopped between the two leaves a guest
with no `/share` and no `/repo`. A session's end stops that guest whatever would
have kept it: a hold, another live session or another worktree. So does `vm.sh
reap`. If it is still there, `vm.sh up` and `vm.sh run` replace it,
`vm.sh exec` refuses it and `vm.sh status` says so. A boot that another process is
still running is left alone.

**A signal stops the guest command too.** A command started through `vm.sh run`
or `vm.sh exec` runs in the guest in a process group of its own, and the call's
stdin stays open while the host side lives. When that ends, by a signal, by KILL
or by a lost connection, a watcher in the guest sends TERM to that group and to
the descendants it finds through their parents, and KILL after about five seconds
to what is left. The VM stays up and other calls in that guest keep running. A
call that ended on its own stops nothing, so what it left in the background stays;
so does a daemon that has already left the command's process tree and group.

**A guest that goes away fails the call.** The client keeps the
connection alive (`ServerAliveInterval=15`, `ServerAliveCountMax=8`), so
a VM halted underneath a running command — by its own deadline, by a
`destroy`, by a host out of memory — ends that command in about two
minutes instead of leaving it waiting for ever. The guest's deadline
(`FLTH_SHARED_DEADLINE`) is an idle timeout, re-armed by every call, so it has to outlast your
longest single call — a whole `vm:guest-test` run is one call — not your
whole suite.

**A lost connection says what stopped the guest.** ssh's own failures are
status 255, and QEMU's ssh settings keep ssh quiet about them. When `run`,
`exec`, `guest-test` or a setup script gets 255, `vm.sh` keeps that status and
prints on stderr, before any teardown frees the evidence, what it found:

```text
vm: exit 255: ssh lost its connection to the guest, or the command itself exited 255.
vm: what stopped it: QEMU paused the guest.
vm: a write to the guest's disk failed. The overlay grows on the host's disk, and a full host disk stops a guest this way.
vm: QEMU says: VM status: paused (io-error)
vm: QEMU says: I/O status: nospace
vm: 16 MB free on the host's disk holding the overlay (<FLTH_STATE_DIR>/tmp); the overlay is 3.49 GiB.
[vm] the guest's console, the last 20 lines of <FLTH_CACHE_DIR>/machines/<project>/console.log:
```

The other answers are a guest that powered itself off, a QEMU that ended with
no power-off on the console, a guest that does not answer, and one that does,
where ssh cannot tell a lost connection from a command that exited 255 itself.

## Run profiles

A suite can declare the prepared environment it needs without changing another
suite's VM. A run profile can isolate tools, system settings or a kernel.
Put `profile = "kernel-oracle"` in its config's `[vm]` section, or
select a profile for a tier with an environment variable:

```sh
FLTH_VM_PROFILE=kernel-oracle chore test:vm
FLTH_VM_PROFILE=another-kernel chore test:vm
```

Each selection applies to the whole session, including its `up`, `run`, `exec`,
`down` and `destroy` calls. Keep that environment for the session's lifetime.
`vm.sh config` reports the selected profile, release, required modules,
fingerprint and machine path; `status` also names the profile.

Create `run-profiles/kernel-oracle.toml` beside the consumer config. The
consumer's catalog takes precedence over the harness's bundled profiles. When
`FLTH_VM_PROFILE_DIR` is set, only that catalog is used.

```toml
[profile]
guest = "debian-12"
modules = "loop"
setup = "prepare.sh"
setup_sha256 = "<64 lowercase hex digits from the preparation script's SHA-256>"

[x86_64]
release = "6.12.57+deb12-amd64"

[aarch64]
release = "6.12.57+deb12-arm64"
```

These releases illustrate the format: choose releases available from your
pinned package source or kernel artifact. The manifest uses the same strict
quoted-string TOML subset as the consumer config. `[profile]` is required;
`[x86_64]` and `[aarch64]` override its fields for the host architecture. A common
`release` is also allowed. Omit it from every section to retain the pinned box's
kernel; preparation changes alone still allocate a separate VM. Once any section
pins a release, every supported host architecture must resolve an exact release.
Unknown or duplicate sections and keys, invalid module names and missing pinned
releases fail before an engine is touched. `modules` is
a whitespace-separated list of names, not paths; ordering and duplicates do not
change the identity. The profile's `guest` takes precedence over `[vm] guest`.
The existing macOS restriction still applies: its base guest must be Debian 12.

The preparation script lives inside the manifest's directory and runs as root
before any consumer joins. It receives `FLTH_GUEST=1`, `FLTH_KERNEL_RELEASE` and
`FLTH_KERNEL_ARCH` (`x86_64` or `aarch64`). `FLTH_KERNEL_RELEASE` is empty when
the profile keeps the box's kernel. When a release is pinned, install that release's
kernel, initrd and matching modules at `/boot/vmlinuz-<release>`,
`/boot/initrd.img-<release>` and `/lib/modules/<release>`. For example, after
configuring a pinned package source, a Debian preparation can install
`"linux-image-$FLTH_KERNEL_RELEASE"`. Keep package or artifact versions and
download checksums in the script: its checksum pins the script's bytes, not
whatever an unpinned download might return. Compute `setup_sha256` with
`sha256sum prepare.sh` on Linux or `shasum -a 256 prepare.sh` on macOS. Scripts
are limited to 64 KiB. Omit both `setup` and `setup_sha256` when the pinned box
already contains the environment required by the profile. For a preparation-only
profile, the complete manifest can be:

```toml
[profile]
setup = "prepare-tools.sh"
setup_sha256 = "<64 lowercase hex digits from prepare-tools.sh>"
```

The first suite takes the profile's boot lock and prepares a persistent disk.
For an explicit release, the harness checks the installed kernel, initrd, module
directory and module dependencies and copies the exact boot files and root
command line to the host. A preparation-only profile keeps the box's boot files
and records its running release instead. Both paths flush the guest and confirm
it stopped. Only then is preparation recorded as
ready. A failed or interrupted preparation is rebuilt on retry. Later boots
check the cached boot files' integrity, boot the selected kernel with matching
initrd and disk, check `uname -r`, and load every required module before admitting
consumers. Corrupt cached files fail with instructions to destroy that selected
profile and prepare it again.

Every test boot remains disposable. Each consumer's ordinary `[setup]` still
runs once per boot and its writes disappear when that boot ends. Put differences
that require separate VMs in the profile preparation; use consumer setup for tools
that can coexist in one guest. The existing refusal of a consumer setup that installs another
kernel still applies.

Profiles share by resolved content: architecture, base guest, exact release,
required modules and preparation bytes. Identical profiles in different
repositories or under different aliases share a VM; different contents get
different machines (`machines/shared-<guest>-p<fingerprint-prefix>/`). A changed
profile never replaces an active guest. Its old guest finishes its sessions and
idle deadline independently; use the old manifest to address it explicitly.
Each profile has its own boot lock, suite list, lifecycle and hotplug devices.
The existing host memory admission check applies before every preparation or
runtime boot. Profiles do not reserve a machine-wide slot.

Set `FLTH_VM_PROFILE_DIR` to a common catalog directory when several repositories
use the same definitions. Without a profile, the existing pinned guest and
`machines/shared-<guest>-disk-tmp/` identity are unchanged.

### ZFS on Linux

The bundled `zfs` profile prepares a Debian 13 guest with the kernel, matching
headers, and OpenZFS DKMS module and tools pinned to a signed Debian snapshot.
The harness loads the module inside the guest before admitting a suite. Select KVM or set `FLTH_ACCELERATOR=tcg` to emulate the guest. The module and utilities are installed only inside the guest.

On Linux, a matching disk pin for the Debian 13 guest architecture selects a
prebuilt disk from the public GitHub Container Registry package
`antimatter-studios/fs-linux-test-harness-zfs-disk`. The host checks the OCI
manifest digest, chunk map, every disk chunk and the whole disk. The first boot
writes one compressed qcow2 into the cache. Later boots read and verify it locally
and write only their temporary overlay and fresh NoCloud seed. All suites
continue to run their own setup inside the guest. Network
errors are retried, and a damaged cache entry is deleted and downloaded again
once. A download that still fails, or whose bytes are wrong, stops the boot. The harness prepares ZFS with DKMS when it has no matching pin, when the profile
or box inputs change, or when the requested disk is smaller than 10 GiB.

Set these variables for the whole session, then run the consumer's guest suite.

```sh
export FLTH_VM_PROFILE=zfs FLTH_SHARED_MEMORY=2G FLTH_SHARED_DISK=10G
export FLTH_SHARED_CPUS=1 FLTH_BUILD_JOBS=1 FLTH_TEST_JOBS=1
chore vm:guest-test
```

Use these settings on a runner with a 4 GiB job limit and a 10 GiB work disk.
The guest ARC is capped at 256 MiB within its 2 GiB of RAM. For tests that
need a pool, use a unique directory under the guest's `/var/lib` for the
file-backed vdev. OpenZFS opens the vdev by path in the kernel, so the file
must be visible outside the suite's mount namespace. Destroy the pool and
remove its directory before the guest command returns. The
[smoke fixture](tests/smoke-zfs/guest.sh) shows the create, write, export,
import and destroy sequence. For suites that also compile on the runner,
finish the build before starting the guest.

To publish a prepared disk, run the **Publish verified ZFS VM disk** workflow on
`main` and select `arm64` or `amd64`. It builds from the pinned Debian catalog,
inspects the sealed disk, and boots it to check the pinned kernel and OpenZFS.
The publish job verifies the OCI layers by digest before it hands back a profile
pin. Download its `zfs-disk-pin-arm64` artifact and add the enclosed
`zfs-disk-aarch64.json` to `run-profiles/` in the release PR. For amd64, use
`zfs-disk-pin-amd64` and save its pin as `run-profiles/zfs-disk.json`.

The Debian OpenZFS packages are used only by the opt-in guest profile. See
the [OpenZFS license](https://github.com/openzfs/zfs/blob/zfs-2.3.9/LICENSE) and
[Debian package copyright](https://metadata.ftp-master.debian.org/changelogs/contrib/z/zfs-linux/zfs-linux_2.3.9-0+deb13u1_copyright).

## Resource profiles

The harness chooses a resource profile from the host running it: `high` on
macOS, `medium` on a Raspberry Pi, and `low` on GitHub Actions or an unrecognized
host. Set `FLTH_RESOURCE_PROFILE=high`, `medium` or `low` to choose explicitly.
The selected profile supplies build and test jobs and the shared guest's memory and
CPUs; `FLTH_BUILD_JOBS`, `FLTH_TEST_JOBS`, `FLTH_SHARED_MEMORY` and `FLTH_SHARED_CPUS` override
those defaults. Guest memory and CPUs take effect when the shared guest next
boots; build and test jobs apply to each call.

| Profile | Guest memory | Guest CPUs | Build jobs | Test jobs |
| --- | ---: | ---: | ---: | ---: |
| `high` | 8G | 8 | 8 | 8 |
| `medium` | 4G | 2 | 2 | 2 |
| `low` | 2G | 2 | 1 | 1 |

A profile does not limit how many runs' trees the guest holds:
`FLTH_SHARED_SLOTS` is 32 on every profile. A worktree's standing run keeps
its slot for as long as the guest is up, so `vm.sh up` and then `vm.sh session`
already take two, and each further worktree takes one more. A root port costs
little, so the guest keeps room for them.

### A suite fits the `low` guest

`low` stays the default on GitHub Actions, and a consumer does not enlarge the
guest with `FLTH_SHARED_MEMORY` or `FLTH_SHARED_CPUS` to make its suite pass: a
CI job's memory, guest included, is the runner's to limit, and a bigger guest
moves the kill from the guest's kernel to the runner. The low guest limits
the RAM QEMU can populate to 2 GiB, including the guest's page cache and
slab. If a suite runs out of memory, check what it holds at once:

- **Run fewer things at once.** Leave `FLTH_TEST_JOBS` at the profile's 1, or
  set `[vm] test_jobs`, and give the job a longer timeout. It caps tests, not
  the threads or child processes inside one test: a test that starts its own
  pool or a tool's default worker count still multiplies memory, so give each
  an explicit limit.
- **Stream images; do not hold them.** A test that reads a whole disk image
  into memory, or several at once, needs the sum of their sizes plus every
  mutated copy. Read the ranges a case needs, open one image at a time, and
  damage a sparse copy on disk (`/tmp` and `TMPDIR` in a run are on the
  guest's disk) instead of a buffer. For read-only ranges on virtiofs, read
  the original in place when the tool supports it. A full guest-local copy
  adds another file whose data can sit in cache.
- **Use direct I/O where it matches the case.** For a guest-local image, an
  aligned direct read avoids filling the guest's file cache. A buffered
  loop device can cache both the backing image and the files mounted from
  it. Use `losetup --direct-io=on` when the backing file supports it and
  check `/sys/class/block/loopN/loop/dio` for the actual mode. On virtiofs,
  bypassing the guest cache can still leave a host cache copy. Keep each
  durability test's own flush, crash, or remount sequence when changing
  its I/O path or dropping clean cache.
- **Keep scratch on disk.** Build targets and caches belong under `/var/cache`
  or the run's `TMPDIR`, both disk-backed; `/dev/shm`, `/run` and any tmpfs
  mount are guest memory.

A failed guest command prints the guest kernel's out-of-memory messages from
that call, so a SIGKILL from the OOM killer is told apart from a test failure.
The guest is shared, so check that the process it names is the suite's own.
A status of 137 is reported as consistent with SIGKILL. The harness also
reports an unreadable kernel log, so a failed log read is visible in CI.

## One guest for every consumer

Consumers using the same run profile share **one guest**. Without a profile,
consumers selecting the same base guest keep sharing its default VM.
Nothing has to be set for it:

```sh
chore test:vm      # in one consumer
chore test:vm      # in another, or another worktree of the same one, at the same time
chore vm:down      # when you are done: stops it if nobody is using it
```

**Each run attaches its own tree** to the running guest (#222): a `vhost-user-fs`
device served by a virtiofsd of its own, hot-plugged into one of the free PCIe root
ports the guest boots with (`FLTH_SHARED_SLOTS`, 32), tagged with the run's id, and
mounted at `/repo` in the run's namespace. `/share` is the consumer's `[share] dir`
in that tree. So a tree anywhere on the host can be tested: a worktree on another
volume or under `/tmp` included, and there is no host directory to set. Attaching
takes about a fifth of a second. A session's run is attached at its first call and
detached when it ends; a call outside any session uses its worktree's standing run,
which stays attached as long as the guest runs. `vm.sh reap` detaches the device of
a run whose session died without ending it.

**A run's virtiofsd never goes while the guest can use its mount.** A request the
guest sends after the daemon has gone never completes, and removing that device then
wedges PCI hot-plug and every new virtiofs mount in the guest until it reboots. So:

- the daemon runs in a session of its own, where no signal to a suite reaches it;
- a run ends in the guest first: its processes are stopped, the loop devices backed
  by its tree detached, and its namespace dropped. Only then is the device removed,
  then its chardev, and only then is the daemon stopped, if it has not stopped by
  itself;
- a daemon that has gone anyway is found by the watchdog each minute and by the next
  call of its run. Its device is removed at once, before anything else runs in that
  run; then the run is ended, and its suites end with **status 75**, saying why.

On a Linux host the device is removed with `device_del`, which q35's ACPI hot-plug
takes in tens of milliseconds. The macOS guest has no ACPI, and its kernel waits five
seconds after `device_del`, so the guest is asked to power the slot off itself, about
a second.

Every consumer joining one boot needs the same harness version: a join from another
is refused, because the guest was given the version's `guest-run.sh` when it booted.

**One boot, each consumer's own setup.** The first suite boots the guest. The machine
is `machines/shared-<guest>-disk-tmp/`, so a consumer naming another `[vm] guest` gets a guest
of that release. Its size comes from `FLTH_SHARED_MEMORY`, `FLTH_SHARED_CPUS` and
`FLTH_SHARED_DISK`, and its idle deadline from `FLTH_SHARED_DEADLINE`, not from a
consumer's `[vm]` section. Each consumer's `[setup]` script runs when that consumer
first joins a boot, one at a time, and tools install alongside each other. Nothing
merges the scripts, and two versions of one tool are not provided for. A setup that
installs a kernel the guest is not running fails that consumer's join, naming both
kernels, because the shared guest does not restart for one consumer (#157, #207).
Setup stays with the boot: after the guest stops each consumer's setup runs again
when it joins. A run profile's preparation is the persistent base beneath
these disposable boots.

**The host's memory is checked before every boot attempt.** The per-guest QEMU
estimate is **guest RAM + TCG translation cache + QEMU overhead**. The cache and
the overhead are zero on KVM and HVF, where the guest's RAM is mapped and only
the guest's own pages are resident; on TCG the cache is 128 MiB by default and
the overhead an allowance of 384 MiB. When TCG sizes its own cache, admission budgets
1 GiB for it. The
overhead is an allowance for QEMU itself, not a measured maximum. A boot needs
the estimate plus **2048 MiB left for the host** in what the host has available: Linux's
`MemAvailable`, or macOS's free, inactive and speculative pages at the page size
`vm_stat` reports. A boot the host has no room for is refused, naming the numbers
and which figure decided it, the machine's `MemAvailable` or the room under the
cgroup limit;
a measurement that could not be made refuses too.

`FLTH_HOST_MEMORY_LIMIT_MIB` optionally rejects an estimate above a fixed
limit, independently of free host memory. Admission prints a `qemu-memory`
line with each term and the limit. This is a preflight limit, not an RSS
ceiling or a cgroup limit; budget separately for disk cache, helper processes,
the runner and other jobs. It does not resize an already-running VM.

On GitHub Actions the estimate must also fit within 3072 MiB, reserving
1024 MiB of a 4096 MiB job budget for the runner and other processes. The
3072 MiB is the job's, not each guest's: a boot counts the estimates of the
guests the job already runs, so the smoke's two 1 GiB profile guests (1408 MiB
each) fit, and a second 1536 MiB guest beside one is refused, naming both
estimates. Each admitted boot leaves its estimate in its machine directory as
`qemu-memory-mib`, and a machine whose QEMU has left the process table no
longer counts. This admission estimate is not a measurement of peak pod
memory; CI must measure the full job to establish that its workload fits.

Each standalone `run` or `exec` and each VM session prints a summary to
stderr when it ends, including on command failure:

```text
flth-memory: guest_ram_mib=<total> guest_peak_mib=<used> host_peak_mib=<peak>
```

The guest supplies its usable RAM from `MemTotal` and its peak of
`MemTotal - MemAvailable`, sampled once per second and at both ends of
the run. Guest usage includes concurrent runs on the same VM. Host peak
comes from the job's cgroup v2 `memory.peak` and covers the entire job.
Unavailable values read `unknown`. Linux guests can return free pages
from their shared memory backing to the host without changing their RAM
allocation.

The harness's smoke and KVM boot and virtiofs probe jobs also report
`flth-job-memory` with the exact cgroup peak in bytes. Dedicated runner
pods require a readable peak at or below 4 GiB. GitHub-hosted jobs report
the cgroup they can read.

A standalone TCG runner can use the same preflight before launching QEMU:

```sh
memory=2048
accel="$("$HARNESS/scripts/qemu-tcg-accel.sh" "$memory")" || exit 1
qemu-system-aarch64 -m "$memory" -accel "$accel" ...
```

Pass the same `-m` value and use the returned `-accel` value without overriding
its `tb-size`. The helper prints the accelerator argument on stdout and the
memory evidence on stderr; it prints no argument when admission fails. The
128 MiB default leaves room above the measured Alpine boot/workload, while
limiting the code cache well below its 1024 MiB QEMU default on the measured
Apple Silicon host. Linux suite performance and overhead may differ.

The CI workflow's manual `tcg_memory_trial` input adds two Debian 12 arm64
jobs to compare the default cache with a 256 MiB override. Each job runs the
smoke consumer's in-guest suite and reports its work time, QEMU's peak RSS
sampled from `smaps_rollup`, and the job cgroup's `memory.peak`.

A consumer's VM-free stub tests can set `FLTH_TEST_MEMINFO` to a Linux
memory report containing `MemAvailable: 67108864 kB`, for example. The
explicit fixture replaces `/proc/meminfo` without a PATH wrapper, so a
test that never starts a VM does not depend on the runner's free RAM.
Low or unreadable fixture memory still refuses admission. Real runs leave
the test variable unset and retain the same host reserve and memory check.

**A suite joining a guest with little memory left is told** (#185): the guest's own
`MemAvailable`, its total, and the suites using it, when what is available is under
`FLTH_SHARED_MIN_AVAILABLE` (2048 MiB), or a quarter of the guest's total memory when
that is less. It still joins. Size the guest from what its
suites use at once: measured on an Apple Silicon host, three suites (two compiling
their whole suites, one running tests) peaked at 6960 MiB used of a guest's memory,
with 2986 MiB still available; six at once, three of them compiling in release, ran a
10G guest out of memory, and its kernel killed processes. `FLTH_SHARED_MEMORY` sets
the size at the next boot.

**A guest whose kernel has oopsed keeps answering** (#196), so a suite on it can go on
and report what follows as its own result. A suite joining such a guest (`vm.sh up`),
and a session ending on it, is told so, naming the first oops in the guest's console
and the process it hit, and where the console is. `chore vm:down` and a new boot give
a kernel that has not.

**The guest stays up between runs**, so a run does not pay for a boot. A suite
registers when its session begins and deregisters when it ends.

- `chore vm:status` lists the suites using the guest.
- A `vm.sh run` or `vm.sh exec` outside any session is on that list for as long as it
  lasts.
- `chore vm:down` stops the guest only when that list is empty. Otherwise it says
  who is using it, leaves the guest up and succeeds.
- A suite that was killed outright never deregisters. Its entry records its
  process, and is dropped before anyone counts.
- `chore vm:destroy` is refused while the list is not empty.
- With nothing asking anything of it, the guest powers itself off after
  `FLTH_SHARED_DEADLINE` minutes, 480 by default.

Registering, booting and the shutdown check take the same lock, so a suite that
registers during a shutdown waits for it and then boots a new guest, and two
suites that both find no guest boot one.

**Each run has its own files.** A session is a run, with a random root on the
guest's own disk, `/var/lib/fs-linux-test-harness/runs/<id>/`, which `FLTH_RUN_ROOT`
names. Its commands run in a private mount namespace where that root's directories
are mounted at `/tmp`, `/var/tmp` and `/mnt`, so a suite's scripts keep the paths they
already use and cannot see another run's.

`/var/cache` is the consumer's, under `/var/lib/fs-linux-test-harness/consumers/`, and
lasts as long as the guest. That is where the family's suites keep their build
directories, so a second run does not build from nothing. A second run of one consumer
at the same time has its own empty one, because two runs cannot share a build directory.
A package registry a suite keeps on the guest's own disk, under `/var/lib` or `/var/cache`,
lasts too.

`guest-test` also copies the tree into the root and mounts the copy at `/repo`,
leaving out `tmp/`, the share and any directory marked with a `CACHEDIR.TAG`. Calls
made by a suite on the host see the live checkout, because that suite writes files
there for the guest to read. A call outside any session uses a standing run of its
worktree, which lasts as long as the guest.

A consumer that declares a cache (`[cache] size`) has `/cache` as a directory on the
guest's own disk, kept across its runs for as long as the guest is up, with no size limit
of its own. The machine has no second disk.

**The end of a run** stops every process in its namespace, TERM and then KILL, detaches
the loop devices backed by its root, and deletes the root. That is what a signal to
one suite does to its commands in the guest, and no other run is touched. A process
that no signal ends, one in uninterruptible sleep (state D), which only a reboot
clears, is named with its state and where in the kernel it waits, and the end goes on
without it: the run's `/var/cache` is freed and its root deleted, and each step that
could wait on it is bounded (#187). If the guest
is lost, every suite using it is named in the report on stderr.

**What a path does not separate.** All runs share one kernel:

- A kernel a consumer's setup installs is not the one running, because the guest does
  not restart for it.
- A kernel crash, or anything that powers the guest off, stops every suite.
- Loop device numbers come from the kernel on request, so a suite that asks with
  `losetup -f` is fine, and one that names `/dev/loop0` or runs `losetup -D` is not.
- Unloading a kernel module, or anything else that changes the kernel for everyone,
  reaches the other suites too.

Issue #157 lists the consumers that do any of these today.

## What stops a VM

In order of precision:

1. **`down`** — `chore vm:down` or a chore `defer:`, which stops the shared guest
   only when no suite is using it, and fails loudly when the guest will not stop.
   A **session's end** — `vm.sh session <command...>` finishing, or the exit trap of
   a script that sources it — ends its run and stops nothing else, unless the boot it
   started did not finish: that guest has no shares, and is stopped.
2. **`reap`** — from `lifecycle: after_all`. It stops a guest whose boot did not
   finish, and drops suites whose process has gone from the list. An idle shared
   guest is not a leak: it is there for the next run, and `reap` leaves it. Fails
   soft, so an unrelated `chore build` is not turned red.
3. **The guest's own deadline** — scheduled inside the guest at every boot
   (`FLTH_SHARED_DEADLINE`), confirmed from logind's record, and re-armed
   by the setup call, `run` and `exec` as the call starts and as it ends (at
   most once a minute, or once in a sixth of a shorter deadline), so it measures
   idleness rather than the boot's lifetime. logind's `/run/nologin` for a
   shutdown's last five minutes does not stop the harness reaching the guest:
   `deadline.sh` comments `pam_nologin` out of the guest's `/etc/pam.d/sshd`. The
   one net that works when the host process is hung or killed.

4. **The watchdog** — one process on the host for a running guest, started with it
   and ended with it. Each minute it asks the guest about memory, disk and processes
   in uninterruptible sleep, and writes what it sees to `watchdog.log` in the machine
   directory; `chore vm:status` shows the last of it. A warning names the process and
   its suite and stops nothing. So does what the kernel writes on the console, which
   is read on the host: an oops, a soft lockup, a hung task, an RCU stall or a panic,
   and a taint that says one happened. A guest that has stopped answering, or a process that
   has made no progress past its limit, which only a reboot can clear, ends the guest,
   whichever suite it belongs to. Every suite on that guest then
   ends with **status 75** and a message naming the reason, so an interrupted run is
   not read as a failure of what it was testing. A process doing heavy I/O is in the
   same sleep for hours, so progress is measured by its time on the CPU and its bytes
   read and written, not by the state alone. A run whose virtiofsd has gone, or has
   left a call waiting on a reply for `FLTH_WATCHDOG_TREE_SECS`, while that run's
   connection has requests outstanding, ends the guest too, and the message names
   the run's tree and its virtiofsd: the guest's kernel never completes a request
   the daemon does not answer, and removing the device under one wedges hot-plug for
   every run (#289). A daemon that has gone with nothing outstanding only ends its
   own run, after its device is removed. The limits are settings.

`hold` (and `chore vm:up`) cancels 3 for a person working in the guest: the guest
stays up until `down` or `destroy` clears the hold. A reboot re-arms the deadline.

## Host setup

`chore vm:host:check` says what is missing on this host. In full:

**macOS (Apple Silicon)**

```sh
brew install --cask hashicorp/tap/hashicorp-QEMU
brew install antimatter-studios/tap/qemu antimatter-studios/tap/virtiofsd   # a build with `virtiofsd --port-version` (1.14.0.2 or newer)
QEMU plugin install the QEMU provider
QEMU plugin install the forwarder plugin --plugin-version 0.7.7
# the box (christhomas/QEMU-rpi-bookworm-arm64) needs no step: the first
# boot fetches it from its public GitHub release (#8)
```

**Linux x86_64** (a CI runner does all of this with the `install-virtiofsd`
action and `scripts/ci-setup-linux.sh`)

```sh
sudo apt-get install qemu-system-x86 qemu-utils
# virtiofsd 1.14.0 or newer, upstream's: on PATH or named in FLTH_VIRTIOFSD.
# Ubuntu 24.04 packages 1.10.0, too old (below). Upstream's release notes link a
# static x86_64 build; or build it:
sudo apt-get install libcap-ng-dev libseccomp-dev
cargo install virtiofsd --version 1.14.0 --locked
# QEMU 2.4.9 from HashiCorp's apt repository, then:
QEMU plugin install the QEMU provider --plugin-version 0.6.3
# and read-write /dev/kvm (the kvm group)
```

Every upstream virtiofsd before 1.14.0 panics in `setxattr` on an extended
attribute name that is not UTF-8, so the guest's call is never answered and the
run hangs (#274). `chore vm:host:check` refuses such a virtiofsd on Linux, naming
the one it found. The macOS port is macOS-only; Linux uses upstream's.

**Linux aarch64.** `apt-get install qemu-system-arm qemu-utils qemu-efi-aarch64`,
upstream virtiofsd 1.14.0 or newer built as above (upstream publishes no arm64
build), and read-write `/dev/kvm`. HashiCorp ships no linux-arm64 QEMU, so a
current one runs from source under bundler, with its plugins in the
Gemfile's `:plugins` group (QEMU's bundler mode does not use
`QEMU plugin install`):

```sh
mise install ruby@3.3.12                       # prebuilt, headers included
mkdir -p ~/.local/share/QEMU-2.4.9 && cd ~/.local/share/QEMU-2.4.9
cat > Gemfile <<'RUBY'
source "https://rubygems.org"
gem "QEMU", git: "https://github.com/hashicorp/QEMU.git", tag: "v2.4.9"
group :plugins do
  gem "the QEMU provider", "0.6.3"
end
RUBY
PATH="$(mise where ruby@3.3.12)/bin:$PATH" bundle config set --local path ~/.local/share/QEMU-bundle
PATH="$(mise where ruby@3.3.12)/bin:$PATH" bundle install
# ~/.local/bin/QEMU: BUNDLE_GEMFILE=~/.local/share/QEMU-2.4.9/Gemfile exec <ruby>/bin/bundle exec QEMU "$@"
```

The box catalogue recognises a plugin loaded either way.

## CI and automated merging

The VM-free checks run with the host's system Bash and Ruby (including
macOS Bash 3.2 and Ruby 2.6). Install `shellcheck`, `timeout` and `jq` as well
(`brew install shellcheck coreutils jq` on macOS). The stub engine executes
Debian guest scripts locally, so it separately needs Bash 4.2 or newer:
on macOS, install `bash` and run
`FLTH_TEST_GUEST_BASH="$(brew --prefix bash)/bin/bash" chore check`.
That selects only the guest interpreter; the host scripts still use
`/bin/bash`. A missing or incompatible guest interpreter fails once,
before the suites start, with the requirement named.

`new_sandbox` uses an explicit `mktemp` template under `TMPDIR`. Tests
that need Unix sockets use a short directory under `/tmp` by default;
set `FLTH_TEST_SOCKET_ROOT` to another short scratch root to keep those
directories elsewhere. The production 103-byte socket limit is unchanged.

After publishing a stable release, CI advances the `latest` Git tag if the
published version is at least as high as the version it currently names.
Older hotfix releases keep their own version tags and leave `latest` in place.

To initialize `latest` after this workflow lands on `main`, manually run
`ci.yml` on `main` with `latest_release` set to the current published version
shown in the release badge. This uses the existing release.

Every pull request, merge-queue group, main push and version-tag push runs
[`.github/workflows/ci.yml`](./.github/workflows/ci.yml):

| Job | Runs on | What a green run proves |
| --- | --- | --- |
| `unit (VM-free, Linux x86_64)`, `unit (VM-free, macOS arm64)` | gate class `linux-x64`, `macos-arm64` | `chore check` with each host's system Bash: every script parses and is shellcheck-clean; the config reader accepts the shipped configs and refuses invalid ones with clear errors; the orchestration against a stub engine (the shared guest's default root, worktrees, the list of suites, the host memory check, boot retries, never taking an unread state for a stop, setup stamping, hold/reap, the session rules); the QEMU engine against stub `QEMU`/`ssh`/`ps`; the guest deadline script; the box catalogue evaluated for all three hosts with hostile inputs refused; and that the harness names no filesystem. |
| `smoke (real VM, x86_64 KVM)` (two jobs per guest, `core` and `guests`) | gate class `linux-x64-kvm` | `chore smoke`: a real Debian VM boots through the harness under KVM; the smoke consumer's setup installs `e2fsprogs` inside it; the machine is the shared guest's and sees the directory holding the checkout, with nothing set; a run that leaves a file, a loop device and a mount behind changes no byte of the machine's disk, and the next boot sees none of it; exit status, output and files cross host↔guest; the reaper leaves the shared guest up; a consumer whose setup installs a kernel is refused; two consumers join one guest at once; a realistic suite (build an ext4 image from host files, read back with `debugfs`, compare, `e2fsck -fn`, collect results on the host) **passes**; the same suite with one byte of file data corrupted **fails with a non-zero exit**; `down` and `destroy` behave. |
| `smoke (real VM, x86_64 KVM, zfs-gated/zfs-hosted)` | gate class `linux-x64-kvm` and GitHub-hosted `ubuntu-24.04` | The bundled ZFS profile boots with the pinned tools and module, and a guest pool preserves data across export and import. A self-hosted run checks the 4 GiB job peak. |
| `smoke (real VM, arm64 TCG, rpi on ubuntu-24.04-arm)`, `smoke (real VM, arm64 TCG, rpi on macos-15)` | GitHub-hosted `ubuntu-24.04-arm` and `macos-15` | The Pi's published disk boots under the QEMU engine with `FLTH_GUEST_BOX=rpi` and `FLTH_ACCELERATOR=tcg`; each leg asserts the verified-published disk line, SSH reports `aarch64`, and `tests/smoke.sh` passes on the same box. Owner direction 2026-12-28: hosted arm64 runners replace unavailable self-hosted HVF/Pi hardware. |
| `ci-ok` | gate class `linux-x64`, else `ubuntu-latest` | Green only if every job above ran and succeeded (a failed, cancelled **or skipped** job fails it). |

A draft pull request runs this pipeline only while it carries the label
`run-pipeline:true`. Without it, only `run-pipeline`, the job that decides,
and `ci-ok` run, both on `ubuntu-latest`, and `ci-ok` fails and names the
label. `macos-host` follows the same rule. `tests/run-pipeline-gate.sh` holds
both workflows to it.

Jobs take their runner from a gate job, `<job>-gate`, placed just before
them. The explicit GitHub-hosted ZFS matrix leg provides a hosted KVM check
when the gate selects a self-hosted runner. The gate job runs on the `antimatter-vps-gate` runner, and its one
step, `runner-gate pick <class>`, answers the label the job runs on: one of
our runners when the class has a free one, otherwise GitHub's. The classes
here are `linux-x64` (`changes`, the Linux unit job, `ci-ok`, `release`),
`linux-x64-kvm` (every job that boots a VM: the smoke jobs and the
`kvm-probe` jobs), `linux-arm64` (the arm64 KVM probe) and
`macos-arm64` (the macOS unit job and `macos-host`). A gate has its job's
`needs` and `if`, so it never picks a runner for a job that will not run; a
matrix job has one gate for all its legs; `ci-ok`, which runs whatever became
of the jobs before it, falls back to `ubuntu-latest` when its gate answered
nothing. The gate never fails a job, and a fork's pull request always gets
GitHub's runner. The two arm64 smoke jobs (`smoke-rpi-arm64`, `smoke-macos-arm64`) are the
named exception: they run directly on GitHub's default `ubuntu-24.04-arm` and
`macos-15` runners with no gate (owner direction for #355, 2026-12-28;
`tests/ci-gates.sh` holds them to those exact labels). The gate accepts no job
name but `gate` or `<job>-gate`.
`.github/actionlint.yaml` declares the gate's label, and `tests/ci-gates.sh`
holds every workflow to this shape and each job to its class.

Our runners' image carries less than GitHub's, so a Linux job installs what
it calls when `runner.environment` is `self-hosted`: the unit job its test
tools, `ci-ok` `jq`, and `release` `gh` and `jq`. `ci-setup-linux.sh` installs
what a VM job needs on either.

No job caches a QEMU box: every guest's disk comes from a pin, checked by
its SHA-256 (`scripts/published-disk.py`), and the QEMU engine boots it.

Every job installs chore through
[`.github/actions/install-chore`](./.github/actions/install-chore/action.yml),
which commits the SHA-256 of each platform's tarball for the pinned chore
version and trusts those hashes, not the release's own `checksums.txt`
(#212). A tarball that passes its pinned hash is kept in `actions/cache`,
keyed by version, platform and hash, so a later run installs it with no
download, and an outage of GitHub's release storage does not stop the job.
A cached or downloaded tarball that does not match fails the job; it never
falls through to another source. The entry saved by a run on `main` serves
every pull request and queue run. To bump chore, download the new release's
tarballs once, check `sha256sum` against its `checksums.txt`, replace the
hashes in the action, and change `CHORE_VERSION` in `ci.yml`;
`tests/install-chore.sh` fails while any platform of the pinned version has
no hash.

Every Linux job that boots or probes a VM installs virtiofsd through
[`.github/actions/install-virtiofsd`](./.github/actions/install-virtiofsd/action.yml),
before `ci-setup-linux.sh`, whose host check refuses the distribution's 1.10.0
(#274). It downloads upstream's static x86_64 build, from the zip linked in the
release notes, checks the zip and the binary in it against SHA-256 hashes
committed in the action, checks that the binary says the version asked for,
keeps the verified zip in `actions/cache`, and exports the binary as
`FLTH_VIRTIOFSD` and on `PATH`. A consumer's Linux CI runs the same action,
pinned to the harness tag it uses:

```yaml
- uses: antimatter-studios/fs-linux-test-harness/.github/actions/install-virtiofsd@<LINUX_HARNESS_REF>   # the tag your harness checkout pins
- run: ../fs-linux-test-harness/scripts/ci-setup-linux.sh
  id: vm-host
```

Upstream publishes no arm64 build, so the action fails on an arm64 runner,
naming the `cargo install` that builds one. To add a version, check the new
zip's binary prints its version and add its line, with both hashes and the
upload id, to the action; `tests/install-virtiofsd.sh` fails while the default
version, the oldest `host-tools.sh` accepts on Linux, has no line.

The tag-only `release` job publishes the tagged CHANGELOG section after
`ci-ok` succeeds.

**The required status check is `ci-ok`.** Branch protection and
auto-merge should require that one name and nothing else, so adding a
job later never needs a settings change. Superseded runs on the same
pull request are cancelled. Before pushing to a lower pull request in a
stack, run `scripts/cancel-pr-pipelines.sh <PR>` from the repository
checkout. It force-cancels queued and running workflows for that pull
request and its stacked descendants; it never pushes. It first requests
ordinary cancellation, then force-cancels only runs that remain active after
a short grace period. Push after it finishes so only checks for the new heads
use runner time. A cancelled required check stays non-green until the
replacement run passes.

The arm64 path (Linux aarch64 under KVM) is proven by `chore smoke` on an
arm64 host rather than in hosted CI: GitHub's hosted arm64 runners do not
expose KVM (checked by the manual `kvm-probe` workflow). The macOS path
has the Apple Silicon smoke evidence recorded under "The VM" (#84, #86,
#89), with the remaining intermittent exec cost failure tracked in #83.

GitHub's hosted macOS runners cannot boot it either: they are M1 virtual
machines with no nested virtualisation, so HVF is unavailable. The
[`macos-host`](./.github/workflows/macos-host.yml) workflow takes it as far
as a hosted runner can, on a `macos-arm64` runner, whenever the box catalogue,
`host-tools.sh` or the QEMU engine changes: the macOS host setup
installs, QEMU has the `vhost-user-fs` device, `host:check` names the
unpublished box and nothing else, and `QEMU validate` accepts the
box catalogue under real QEMU and the forked provider. It records whether
the runner can start an HVF guest, and warns if one ever can. It is not
part of `ci-ok`.

## Tool objects: what a script installs, built once

Anything a script installs (a toolchain, packages, a built tool) can be an **object**,
keyed by what goes into it, so that runners use it instead of installing it again. Every
repository has this one beside it:

```bash
key="$(../fs-linux-test-harness/scripts/tool-object.sh key ../fs-linux-test-harness/recipes/rust-1.95.0.sh)"
TOOL_OBJECT_CACHE="$RUNNER_TEMP/tool-objects" \
    ../fs-linux-test-harness/scripts/tool-object.sh get ../fs-linux-test-harness/recipes/rust-1.95.0.sh "$RUNNER_TEMP/rust"
```

In a workflow, `actions/cache` carries the cache directory between runners:

```yaml
- id: rust-key
  run: echo "key=$(bash ../fs-linux-test-harness/scripts/tool-object.sh key ../fs-linux-test-harness/recipes/rust-1.95.0.sh)" >> "$GITHUB_OUTPUT"
# Pin actions to exact commits: whoever can move a tag can run code beside the objects.
- uses: actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830 # v4.3.0
  id: rust-object
  with:
    path: ${{ runner.temp }}/tool-objects/${{ steps.rust-key.outputs.key }}
    # The newest save for this key. Each save has a name of its own, since GitHub never
    # overwrites an entry: that is how a damaged copy gets replaced.
    key: tool-object-${{ steps.rust-key.outputs.key }}-${{ github.run_id }}-${{ github.run_attempt }}
    restore-keys: tool-object-${{ steps.rust-key.outputs.key }}-
- name: Rust
  id: rust
  env:
    TOOL_OBJECT_CACHE: ${{ runner.temp }}/tool-objects
  run: |
    bash ../fs-linux-test-harness/scripts/tool-object.sh get ../fs-linux-test-harness/recipes/rust-1.95.0.sh "$RUNNER_TEMP/rust"
    echo "RUSTUP_HOME=$RUNNER_TEMP/rust/rustup" >> "$GITHUB_ENV"
    echo "$(echo "$RUNNER_TEMP"/rust/rustup/toolchains/1.95.0-*/bin)" >> "$GITHUB_PATH"
# Only a push to main publishes. `publish` builds the object itself.
- name: Publish the Rust object
  if: github.event_name == 'push' && github.ref == 'refs/heads/main' && steps.rust.outputs.source == 'built'
  env:
    TOOL_OBJECT_CACHE: ${{ runner.temp }}/tool-objects
    TOOL_OBJECT_PUBLISH: '1'
  run: bash ../fs-linux-test-harness/scripts/tool-object.sh publish ../fs-linux-test-harness/recipes/rust-1.95.0.sh
- uses: actions/cache/save@0057852bfaa89a56745cba8c7296529d2fc39830 # v4.3.0
  if: github.event_name == 'push' && github.ref == 'refs/heads/main' && steps.rust.outputs.source == 'built'
  with:
    path: ${{ runner.temp }}/tool-objects/${{ steps.rust-key.outputs.key }}
    key: tool-object-${{ steps.rust-key.outputs.key }}-${{ github.run_id }}-${{ github.run_attempt }}
```

**The trust comes from who may write, not from the seal.** A seal shows that an object was
damaged; whoever can write an object can seal what they like. So:

- A mounted object is used only from a read-only mount (Linux), owned by root, with no
  write bit anywhere in it and nothing mounted inside.
- A cache folder is used only if the job cannot write it, or it is under `RUNNER_TEMP`,
  the job's own and writable by nobody else. The same is asked of the object's folder, its
  seal and its archive, none of which may be a link. With `actions/cache`, the writers are those
  GitHub lets save to that cache scope: anything a push to main runs can publish.

- `get` takes the object from a read-only mount (`TOOL_OBJECT_MOUNTS`, default
  `/opt/tool-objects`; no server provides one yet), else from `TOOL_OBJECT_CACHE`, else runs
  the recipe, and says which and how many bytes it wrote. A restored object is written to
  the runner's disk: it saves the download and the installer's work, not that write.
- `publish` builds the object and publishes what it built. It needs `TOOL_OBJECT_PUBLISH=1`
  and a push to `refs/heads/main`; any other event, or either unset, publishes nothing. It
  never overwrites a key.
- An object with no seal, another key's seal, an archive or contents that are not the sealed
  ones, a setuid or setgid file, a pipe or device, or a link leading outside it is refused,
  and the recipe runs.
- A recipe is `bash <recipe> <dest>` installing into `<dest>` only, with a fixed `PATH` and a clean environment;
  its header (`# tool-object: name|version|file|env`, `weekly`) names what else the key
  covers.

## The prepared guest layer (off unless one is there)

A **layer** is a qcow2 over the box image holding what a setup script installs, so a new
machine starts with it installed. A machine uses one only when both of these are set and
the layer for them passes every check; otherwise it is made over the box, as before.

- `FLTH_LAYER_DIR`: the folder of layers.
- `FLTH_LAYER_SETUP`: the script the layer is built from. It runs as root in a guest of its own with no
  `/repo` or `/share`. Your `[setup] script` still runs on every join, as before.

`scripts/layer-build.sh`, run from the consumer, builds it: boot a new machine over the box,
run the setup (a setup that changes a kernel makes no layer), scrub (machine id, host id,
iSCSI initiator name, SSH host keys, cloud-init's instance data, random seed,
apt caches, logs; no key but the box's may be trusted), power off, compact, seal. Linux
hosts only, and not with a run profile. The box's image is unpacked from the box its
catalogue pins and checked by its SHA-256, so no QEMU box cache is needed.

- **Key:** box and version, disk size, architecture, setup, the harness's setup and scrub
  scripts, and the ISO week, so security updates arrive weekly. A job keeps the week it first
  chose. **The key does not hold what the setup downloads:** packages can change within the
  week, so two layers with one key can differ.
- **Chain:** box, layer, machine image, disposable overlay. Nothing of the layer is copied.
- **Changed layer:** the machine records the key and the layer's SHA-256. If either differs,
  or the layer is gone, the next boot destroys the machine and makes it again.
- A layer that names an external data file is refused.
- **Path:** the layer names the box image by absolute path; on a host that keeps the box
  elsewhere it is refused and the box is used.
- **Trust comes from who may write**, as for tool objects: the folder must be unwritable to
  the job, or the job's own under `RUNNER_TEMP`. A build writes only to such a folder, or on
  a push to main with `TOOL_OBJECT_PUBLISH=1`. A layer on a workstation, in a folder you can
  write that is not under `RUNNER_TEMP`, is therefore not used.

Nothing publishes or shares a layer yet. CI builds a throwaway one and boots from it
(`tests/smoke-layer/run.sh`). Whether GPL tools may be in a published layer is undecided.

## Relation to fs-windows-test-harness

[`fs-windows-test-harness`](https://github.com/antimatter-studios/fs-windows-test-harness)
is the same idea for drivers that must run on Windows: a Mac-side
orchestrator driving a Windows VM over SSH with a scenario matrix. This
harness is the Linux counterpart and follows the same family rules —
consumed as a sibling checkout, configured by a TOML file
at the consumer's root named after the harness, filesystem knowledge
kept in the consumer. It is deliberately smaller: it provides the
environment and leaves the tests to the consumer, with no matrix or
scenario runner of its own.

## Roadmap / not yet

Explicitly **not** in this version:

- **FUSE mounts** of a driver under test inside the guest.
- **Differential testing against the kernel's own drivers** (the same
  operations through the driver and through the in-kernel filesystem,
  results compared).
- **A randomised operation generator.**
- An engine other than QEMU.
- An arm64 job in hosted CI (waiting on hosted runners with KVM).

## License

[MIT](./LICENSE).

## Provenance

Extracted from three diverged copies of the same oracle-VM tooling in
`rust-fs-ext4`, `rust-fs-xfs` and `rust-fs-btrfs` (`scripts/vm.sh`, a
`vm-slot.sh` since removed, `vm-session.sh`, `tests/debian/box catalogue`). Each
copy had fixes the others lacked; this repository takes the most correct
version of each behaviour and removes everything filesystem-specific.
The consumers move onto it together, each in its own pull request.
