# Working in fs-linux-test-harness (agent guide)

A generic Linux test VM for repositories that need a real Linux kernel and
real Linux tools to test against. It owns the VM's lifecycle (`up`, `run`,
`exec`, `put`, `down`, `reap`, `hold`, `destroy`), on one guest that every
consumer on the host shares, the shared directory, the consumer
repository mounted at `/repo`, and the guest's own poweroff deadline. It knows
nothing about what a consumer tests: no filesystem, no toolchain, no package.
A consumer checks it out as a sibling (`../fs-linux-test-harness`), following the
`latest` tag, includes `vm.chores.yml`, and brings its own setup script.

This file is the fast path for an agent picking up work here. It points at the
existing docs rather than duplicating them:

- **README** → `## The contract`, `## Consumer test contract`, `## The VM`,
  `## One guest for every consumer`, `## What stops a VM`, `## CI and automated merging`.
- **CHANGELOG.md** → what each tag contains, and `[Unreleased]`.
- **`.github-guard`** → the one required check, `ci-ok`.

The section between the BEGIN/END markers below is **shared, byte-identical,
with every repository in this family**. Do not edit it here: change the
canonical copy and propagate it, or rust-fs-core's `scripts/agents-core-check.sh`
(run in place from `../rust-fs-core`) will fail.
Everything after the END marker is specific to this repository.

<!-- BEGIN SHARED BLOCK: agent-core v11 sha256:11b06c3263f4733b9377a2c41afc50619d85679c0e4144cf21c4210744dc113e -->
## Claiming work

Several agents work these repositories at the same time. Before you start on
an issue, claim it, so nobody else spends a session on what you are already
doing. The lock is a **GitHub label**, because labels are shared state that
every agent can read and change without posting comments into the thread.

**Before starting.** Check, claim, then read back:

```sh
gh issue view <N> --json labels                      # holds `claimed`? pick another
gh issue edit <N> --add-label claimed --add-label claim/<session>
gh issue view <N> --json labels                      # read back and confirm
```

`<session>` is your session name — `agent-<random4>-<isodate>`, e.g.
`agent-3f7c-2026-09-22`. Create the `claim/<session>` label if it does not
exist.

**Resolving a race.** Adding a label is not compare-and-swap: two agents can
both add `claimed` and both believe they won. That is what the read-back is
for. If it shows more than one `claim/*` label, the **lexically lowest**
session keeps the issue; every other agent removes its own `claim/*` label and
picks different work. Each racer computes the same answer independently, so no
further coordination is needed.

**When you finish or stop.** Remove both labels — on merge, or the moment you
abandon the work:

```sh
gh issue edit <N> --remove-label claimed --remove-label claim/<session>
```

Delete your `claim/<session>` label from the repository at the end of your
session so they do not accumulate.

**Reclaiming a stale claim.** An agent that dies holding a claim would block an
issue forever. If `claimed` was applied more than 12 hours ago and the holder's
branch has no commits since, any agent may take it: remove the stale `claim/*`,
add your own, and say so in the issue.

**This is a convention, not a fence.** Nothing enforces it. An agent that
ignores it duplicates work; it cannot corrupt anything. Honour it anyway.

## Findings become issues before a tracking issue closes

A review, an investigation, or the work under an umbrella issue turns up
things beyond what it set out to do. File each finding as its own issue --
what was seen, where, and what would show it fixed -- and cite it in the
tracking issue **before** that issue closes. A finding left in a comment, a
pull request description or a transcript is lost when the issue that held
it closes; an open issue is where the next agent looks.

## Work in a worktree

Every working copy is a **git worktree** of an existing checkout, made with
`git worktree add`. Never `git clone` a second, unlinked copy — not for a
branch, a PR, a review, or a sibling you need at another ref:

```sh
git -C <checkout> fetch origin
git -C <checkout> worktree add <path> -b <type>/<name> origin/main   # new work
git -C <checkout> worktree add --detach <path> <tag>                 # a sibling at a pinned ref
git -C <checkout> worktree remove <path>                             # when done
```

A worktree shares the checkout's objects and remotes, and `git worktree list`
shows it to every agent on the machine, so nobody else mistakes it for
abandoned work or loses track of it. An unlinked clone copies all the history
again, is invisible to that list, and gets left behind in `/tmp` long after the
work that made it is merged. Remove your worktree when you finish.

## Skills to use

- **`dev-loop`** — the required loop for any non-trivial change: baseline the
  full suite → change → re-run (no baseline test may regress) → enhance tests →
  vet. Always run it.
- **`commit`** / **`pr`** — for grouping commits and opening pull requests.

Each repository names any further skills of its own below.

## A bug fix starts with a red

**Prove it is broken first** — a failing test — *then* fix it, *then* prove
that same test is green, *then* confirm the full baseline still passes. Never
write the fix before you have a red. A fix with no failing test to its name is
a claim, not a result. The test stays, and guards against the bug returning.

**The pattern never changes. Only where you prove it does.** Prove the red and
the green in CI, or in the test harness on a local machine when your
instructions allow it. It is the same test harness and the same tests. Running
them locally saves pipeline runs when the machine has more power than the CI
runners. Without such an instruction, use CI.

- Red and green in the harness: push the test and the fix as one commit, and
  quote the failing output in the pull request, naming the commit it ran on.
- Red and green in CI: push the test alone, let that run finish, then push the
  fix to the same branch with the test untouched, and link the run in the pull
  request.
- Either way, red and green belong to one pull request on one branch. Never
  put a fix in a second pull request, stacked or not.
- A red that fails for another reason proves nothing. Read it.

## Nothing skips

A test that cannot run **fails**, naming the task that would provide what it
needed. Never add an early return for a missing fixture, tool or VM: a skipped
test reads exactly like a passing one, and a suite that quietly declines to run
is indistinguishable from a suite that passes.

Where a tier reports skips or ignored tests, that is a gate, not a note.

## Validate against something that is not us

A driver's own readers share its interpretation of the format, so they cannot
catch a misreading: the mistake is baked into the fixture *and* the parser, and
they agree with each other while disagreeing with every real filesystem. Unit
tests over self-built fixtures prove self-consistency, not correctness.

Every structure that is parsed or written gets a cross-validation test against
an **independent oracle** — the platform's own tools, a real kernel, or a third
implementation — before it is considered done. Each repository names its
oracles below.

## Checks that guard data are never weakened

These drivers read and write real disks, and an application mounts them on
people's machines. A checker that wrongly calls a damaged volume clean, or a
test loosened until it passes, hides a defect that can destroy data nobody can
get back. So, for every agent and every contributor:

- **Never skip, disable, relax, quiet or retarget a test, gate, checker,
  floor, budget or pass/fail rule to make a run go green.** That includes
  turning a failure into a warning, narrowing what a gate accepts, dropping a
  case, lowering an executed-case floor, and raising a budget to hide a
  regression. A budget may be raised only for a run that passed everything,
  with the measurement written beside the row.
- **Never add a baseline line, expected-failure entry or ignore to make a
  disagreement disappear** unless there is an issue for it *and* evidence of
  which side is correct. "Probably harmless" is not evidence.
- **When the driver and an independent oracle disagree,** work out from the
  on-disk format and the oracle's own behaviour which side is right. If the
  driver is wrong, fix the driver: the failing test first, then the fix, the
  test untouched. If the oracle is wrong or the difference is correct, say why
  with evidence in the issue.
- **If you cannot tell which side is right, stop and report it as blocked**
  with what you tried. A blocked item is a good result; a convenient guess is
  not.
- **Changing what a gate accepts is the owner's decision,** never an
  agent's. Propose it in an issue with the numbers and leave it open.
- A change that touches a gate, a floor, a budget or a baseline says so
  plainly in its pull request, and names which of these it is.

## Output is budgeted

Test tiers run through `scripts/tier.sh`, which runs the suite **quietly**: the
whole run goes to `tmp/logs/<tier>.log`, a pass prints one verdict line naming
that log, and a failure prints the verdict, the command's status and the log's
path — `--tail N`, or `OUTPUT_BUDGET_FAIL_TAIL=N`, prints the tail for whoever
is watching. **Read the log**: a failing tier names it and does not recite it.
CI keeps the logs as an artifact, so the detail is always retrievable.

The budget caps the log, not merely what is shown, and every number in the
table was measured. A passing run that exceeds its budget by up to 10% warns.
A passing run that exceeds its budget by more than 10% **fails**.

The reader who pays most for a noisy suite is an agent that re-reads its whole
transcript on every step, and so pays for one loud run many times over. If a
tier legitimately grows, raise its row **with the measurement that justifies
it**. Do not silence output to fit, and do not route around `tier.sh`.

## Commits and branches

- Branches are `<type>/<name>`, matching the commit type: `fix/`, `feat/`,
  `ci/`, `docs/`, `chore/`, `test/`.
- A commit is a subject plus flat one-sentence bullets. Subjects are
  declarative, not imperative: "the run-end bound is checked", not "check the
  run-end bound".
- **No AI attribution and no co-author trailers**, in commits or in pull
  request descriptions.
- `main` takes **squash merges only**.
- **Bring a branch up to date before every push.** `git fetch origin`, and
  if its base has moved -- the layer below it in the stack, or `main` at the
  bottom -- rebase onto the base first, resolving any conflicts then, while
  they are small. Synced first, the run
  tests the branch close to how it will land. And a branch synced at every
  push never goes stale: each sync takes in only what landed since the last
  one, so conflicts stay few and small. Sync when you are pushing anyway; a
  push made only to bring a branch up to date buys a whole CI run and
  nothing else.
- **`main` merges through a merge queue.** A stack whose pull requests'
  own CI is green goes into the queue: `gh stack merge <stack> --yes` adds
  every layer up to the one named. Never queue a stacked pull request with
  the REST `merge-async` call: it answers "enqueued" and queues nothing. The
  queue tests each group on a temporary branch, `main` plus the queued pull
  requests in order, and squash-merges each one only when that run is green,
  so what lands is exactly the tree CI ran. That run is what "branches must be up to
  date" used to buy, at one run per group instead of one per pull request per
  merge: never update a branch only so that it can merge. Every workflow
  that gates `main` triggers on `merge_group`, or the queue never sees its
  result and nothing merges.

## One stack per repository

Every repository lands its pull requests as one stack, whether or not they
touch the same files. Conflicts are then paid for once, when a pull request
joins the stack, instead of again in the merge queue after every merge.

- **A new pull request goes on the top.** Ask
  `../rust-fs-core/scripts/stack-base.sh` (run in place; in rust-fs-core
  itself, `scripts/stack-base.sh`): it prints the head branch of the top of
  the stack, or `main` when nothing is open. Rebase onto that branch, resolve
  every conflict locally while you do, and build and lint the result before
  you push. A merge that is clean on your machine is clean in CI, so a
  conflict that reaches the queue means the base was stale or the technique
  was wrong. Then link the pull request into the stack: `gh stack link
  <stack> <pull request>`.
- **One squashed commit per layer.** Squash the branch to one commit on the
  layer below before it joins, so the layers above replay without resolving
  anything again.
- **The queue still tests every layer.** It runs the full pipeline on `main`
  plus each layer and the layers below it, and squash-merges each layer as
  its own commit, so nothing lands untested and `main` stays bisectable.
- **A red layer stops the stack.** Fix it in place, on its own branch, then
  replay every layer above it with `git rebase --update-refs` and push them
  together. Do not move a red layer to the top: the layers above were
  resolved against it. Take a layer out only when its fix cannot come soon,
  and say so on its pull request.
- **Never delete a branch a pull request is based on.** Deleting it closes
  every pull request above it, and none can be reopened while it is gone.

## Changelog entries are fragments

A pull request never edits `CHANGELOG.md`. It adds one file under
`changelog.d/`, named for its branch (`fix/run-end-bound` writes
`changelog.d/fix-run-end-bound.md`), holding one or more `### Added`,
`### Changed`, `### Fixed` (or any other) headings, each over `- ` entries.
Pull requests open at the same time then never conflict over the top of one
file. A change no consumer would notice -- tests, CI, documentation -- adds
no fragment.

A release gathers them: `../rust-fs-core/scripts/changelog-gather.sh
VERSION` writes every fragment into a dated `## [VERSION]` section of
`CHANGELOG.md` and deletes the fragments, in the release commit. An entry is
a fragment until it ships and a line of `CHANGELOG.md` after, never both.
`chore lint` runs `changelog-check.sh`: every fragment is well formed, and
`CHANGELOG.md` holds no unreleased entries of its own.

## Project rules

- **No GPL/LGPL/AGPL dependencies.** Permissive only (MIT/BSD/Apache).
  Shelling out to a copyleft CLI as a *test oracle* is fine — linking or
  copying it is not.
- **Each of these is a standalone project.** Never mention a consuming
  application in the README, the source, or CLI help.
<!-- END SHARED BLOCK: agent-core v11 -->

## Where the shared block does not map cleanly

- **"Output is budgeted"** names `scripts/tier.sh`. There is no `tier.sh`
  here and no output-budget wrapper: the canonical wrapper lives in
  `rust-fs-core`, which consumers resolve at run time, and this repository
  deliberately keeps no copy (CHANGELOG, `### Removed`). The harness's own
  suite is small and prints one `PASS`/`FAIL` line per check. Keep it that way:
  a test that starts printing a transcript is a defect here.
- **"Validate against something that is not us"** means **a real VM**. The
  unit tests drive the orchestration through a stub engine that answers from
  files. That proves the harness agrees with itself, and nothing more. What
  the harness promises about a guest is checked in `tests/smoke.sh`, against a
  booted Debian guest and its own tools: logind for the poweroff deadline,
  dpkg for the package manager's lock, and `mkfs.ext4`/`debugfs`/`e2fsck` for
  a suite that must pass and a corrupted one that must fail. A promise about
  the guest with no smoke check is a claim.

## Running tests

```sh
chore check           # tests/run.sh: bash -n, shellcheck, ruby -c, every test
bash tests/vm.sh      # one test file (VM-free, seconds)
chore smoke           # boots a REAL VM (KVM on Linux, HVF on macOS), up to 90m
chore host:check      # what this host is missing to run the VM
```

`tests/run.sh` finds every `tests/*.sh` by glob, apart from `lib.sh`, `run.sh`
and `smoke.sh`, so a new test file needs no registration. `shellcheck` and
`ruby` are **required**: a missing one fails the run, it does not skip. The files
run several at once (`run_suites` in `tests/lib.sh`; `FLTH_TEST_JOBS`, by default
the host's CPUs up to four), each printed whole and in order (#215), so a test must
not depend on another running at the same time or not: its sandbox is its own.

The host scripts support system Bash 3.2 and Ruby 2.6. VM-free guest scripts
need a separate Bash 4.2+ interpreter: on macOS use
`FLTH_TEST_GUEST_BASH="$(brew --prefix bash)/bin/bash" chore check` after
`brew install bash shellcheck coreutils jq`. This does not replace host Bash.
The suite fails once up front when the guest interpreter cannot run the
deadline's time-format `printf`. `timeout` is required for the apt checks.
Set `FS_CORE_ROOT` to the pinned core checkout when it is not the sibling.
`new_sandbox` respects `TMPDIR` through an explicit template; socket tests
use a short root selected by `FLTH_TEST_SOCKET_ROOT` (default `/tmp`).

CI (`.github/workflows/ci.yml`):

| job | proves |
|---|---|
| `unit (VM-free, Linux x86_64)`, `unit (VM-free, macOS arm64)` | `chore check` on Linux and macOS arm64, using each host's system Bash |
| `smoke (real VM, x86_64 KVM)` | `chore smoke` on a runner with KVM; two jobs per guest, the halves `FLTH_SMOKE_PART=core` and `=guests` of `tests/smoke.sh`; the steps that always boot Debian 12 run for that guest only |
| `ci-ok` | the single required check: every job above ran and succeeded |

A draft runs the pipeline only while it carries the label `run-pipeline:true`;
without it `ci-ok` fails. The job `run-pipeline` decides, on `ubuntu-latest`
and with no gate, and every other job follows its answer
(`tests/run-pipeline-gate.sh`).

Every other job in every workflow takes its runner from a gate job, `<job>-gate`,
just before it: `runs-on: antimatter-vps-gate`, one step `runner-gate pick
<class>`, and the job runs on `${{ needs.<job>-gate.outputs.runner }}`. The
gate has the job's `needs` and `if`; `ci-ok`, with `if: always()`, adds
`|| 'ubuntu-latest'`, and its gate does not run for a draft that was held back. A matrix job has one gate for every leg, so legs of
different classes are separate jobs (`unit-linux`, `unit-macos`). A job that
boots a VM asks for `linux-x64-kvm`. A job that only calls a reusable workflow
(`branch-reap`) has no gate. Our runners lack tools GitHub's have: a Linux job
installs what it calls in a step under `if: runner.environment ==
'self-hosted'`. `tests/ci-gates.sh` holds every workflow to all of this and
each job to the class listed in it, so a new job is added there too, and
`.github/actionlint.yaml` declares the gate's label.

The Linux aarch64 path and the Pi box are proven in CI on GitHub's default
`ubuntu-24.04-arm` runner under TCG (`FLTH_GUEST_BOX=rpi FLTH_ACCELERATOR=tcg`,
`tests/smoke-rpi/run.sh` plus `tests/smoke.sh`), and the macOS arm64 smoke runs
on the default `macos-15` runner under TCG for the same Pi box because hosted
macOS runners cannot nest HVF. These two jobs run without a gate (owner
direction for #355, 2026-12-28). Earlier Linux aarch64 evidence came from
`chore smoke` on an arm64 host by hand (hosted arm64 runners expose no KVM). Apple Silicon smoke evidence was
recorded on 2026-11-20 (#162, #164): one `tests/smoke.sh` run from `main`
at e0458d2, using the virtiofsd port release 1.14.0.1 (its `--version`
prints 1.14.0), `the forwarder plugin` 0.7.8,
`the QEMU provider` 0.6.0, QEMU 10.2.2 and the guest kernel
`6.1.0-42-cloud-arm64`. It passed 250 of 251 checks, among them both
`O_DIRECT` checks and the hard-link checks of #162. The one failure was the
exec cost check in #83 (295.1ms per call, not 20% faster than 365.8ms with
a fresh SSH connection). Earlier runs on 2026-11-03, with virtiofsd 1.14.0
and plugin 0.7.5 (#84, #86, #89), failed the same check in one run of three.
Describe that recorded result, not an unconditional pass: #83 still fails
on some Mac smoke runs.

Hosted macOS runners cannot boot it (no nested virtualisation, so no
HVF); `macos-host.yml`, outside
`ci-ok` and run only when the box catalogue, `host-tools.sh` or the QEMU
engine changes, proves the host setup installs and the box catalogue
validates under the real forked provider on a `macos-arm64` runner, and nothing more.

**Do not boot VMs from an agent on a shared host** unless you were asked to.
A VM takes gigabytes, and the smoke run's guest sits beside the one every
consumer on the host shares. Run the VM-free tests locally and let the `smoke`
job boot the guest.

## The house style of a test

`tests/lib.sh` supplies `ok`/`bad`, `check_eq`/`check_contains`/`check_lacks`,
`new_sandbox` (a `mktemp -d` with `FLTH_CACHE_DIR` and `FLTH_STATE_DIR` inside
it, so the real machines are never touched) and `finish <name>`, which
prints `PASS  <name> (N checks)` and sets the exit status.

- **`make_stub_harness`** copies `scripts/` into the sandbox with
  `tests/stubs/engine.sh` as the engine, and puts a no-op `sleep` and a
  logging `shutdown` on `PATH`. A background wait that relies on `sleep` does
  not wait there.
- **The stub engine runs guest scripts on the host**, with the guest's fixed
  paths rewritten into the stub directory: the setup stamp under
  `/var/lib/fs-linux-test-harness`, the hold marker and the deadline stamp in
  `/run`, and `/repo`. A new fixed guest path needs a rewrite line there, or
  the test will touch the host's real path.
- **Guest scripts** (`guest/*.sh`) are tested standalone, the way
  `tests/deadline.sh` and `tests/apt-ready.sh` do it: `sed` their absolute
  paths into a sandbox and stub the commands they call.

## What `tests/generic.sh` will refuse

- **No filesystem, filesystem tool, language, toolchain or package manager
  named in `scripts/`, `` or the chore files, comments included.**
  "btrfs" in a comment fails the build. Filesystem knowledge belongs to the
  consumer, and so does knowing how to build it.
- **Every public `vm.sh` command needs a task in `vm.chores.yml`.** "Public"
  means a `#   vm.sh <cmd>` line in `vm.sh`'s usage header. Internal plumbing,
  such as `session-begin` and `session-end` that `vm-session.sh` calls, is
  documented outside that list, not given a task.
- **The pieces that must agree, agree.** The hold marker, the share and repo
  mount points, and the box cache key are each read from their one definition
  and compared.

## Things a newcomer trips on

- **QEMU is only ever driven through `scripts/vm.sh`.** The box catalogue
  reads `FLTH_*` variables that `engine_prepare` exports, and it stops at the
  first missing one if run by hand.
- **There is one guest, and nobody has a VM of their own (#220).** The machine is
  `machines/shared-<guest>/`, and it shares no host directory at boot: each run
  attaches its own tree while the guest runs (#222), a `vhost-user-fs` device on a
  free root port, served by a virtiofsd of its own (`engine_attach_tree` in
  `scripts/lib/engine-QEMU.sh`, through `scripts/lib/qmp.pl`), and mounts it
  over `/repo` in a private mount namespace (`scripts/lib/guest-run.sh`, sent to the
  guest at boot). Calls into the guest go through `guest_call_script`, after
  `shared_attach`. `tests/stubs/engine.sh` records attachments and runs the guest's
  side here with logging stand-ins for `mount`, `unshare` and `nsenter`; tests that
  drive the real engine get a stand-in QMP (`tests/stubs/qmp-server.pl`, started by
  `$FLTH_TEST_QMP_START`) and virtiofsd (`tests/stubs/virtiofsd`).
- **A virtiofsd must never go while the guest can use its mount.** A request sent
  after the daemon has gone never completes, and removing the device then wedges
  hot-plug for the whole guest until it reboots. So a run ends in the guest before
  its device is removed, the device goes before its daemon is stopped, and a daemon
  that died anyway has its device removed before anything else runs in that run.
  Keep that order in any new path that ends a run.
- **A run's writes are gone when its boot stops.** Every test boot is disposable
  (QEMU `snapshot=on`), and each consumer's setup runs again on the next boot it
  joins. A test that wants the guest to remember something between boots is
  asking for the state bleed this exists to prevent; `tests/disposable.sh` holds
  the orchestration to it, `tests/smoke.sh` proves it on a real disk. A
  consumer's declared cache (`[cache] size`, mounted at `/cache`) is a directory
  of the guest's and lasts as long as the guest. Base-disk scratch preparation
  and run-profile preparation keep their writes; only a profile's boot files
  are passed to QEMU.
- **Status 255 from a call into the guest is ssh's or the script's.** `vm.sh`
  keeps it and reports what it found on stderr (`report_lost_guest`, #105). A
  new path into the guest goes through `guest_run` or it gets a bare 255.
- **On macOS the guest's kernel is not on its disk.** The box's own
  box catalogue starts QEMU with `-kernel` and `-initrd` naming files beside the
  box, with no firmware, so a kernel a setup installs is never run. The shared
  guest refuses such a setup anyway, naming both kernels (#157), and the kernel
  step of `tests/smoke.sh` proves it.
- **On macOS nothing in the guest listens for host file events.** The forwarder
  plugin stays enabled, because disabling it stops the boot, but its guest
  receiver wrote into the files an event named and truncated one it read as
  empty, which emptied a payload the host had just written (#84). The box catalogue
  gives the plugin `guest/notify-receiver-off.sh` instead, and says why
  that stays with notify-forwarder v1.2.1, which no longer writes data (#87).
- **The forwarder's record has two forms.** `notify_watcher_host_pid` holds a pid
  a line up to plugin 0.7.5, and a pid and its identity from 0.7.7. A host may have
  either, so `engine_QEMU_stop_forwarders` reads both, and the session end stops
  them on a guest that powered itself off, where no halt runs (#135).
- **The deadline (`FLTH_SHARED_DEADLINE`) is an idle timeout.** Every `run` and `exec` re-arms it
  as the call starts and ends, so a single call longer than it (a whole
  `guest-test` run is one call) is still cut off.
- **A scheduled shutdown would refuse logins.** logind writes `/run/nologin`
  for the last five minutes, and a deadline of five or less is inside them from
  the start, so `deadline.sh` takes `pam_nologin` out of the guest's sshd
  stack (#150). The smoke run's five-minute guest holds it to that.
- **Unix socket paths are limited to about 104 bytes.** Sockets the harness
  makes live under `FLTH_STATE_DIR`, never under the caller's `TMPDIR`.
  `FLTH_CACHE_DIR` holds the shared machine, so moving it for one repository
  gives that repository a guest of its own.
- **`unknown` is never `stopped`.** A state that could not be read is not taken
  for a stop, so nothing boots beside it. Do not "simplify" that away.
- **Work in a worktree with its own `tmp/`**, and point `TMPDIR` at it, so
  sandboxes stay off a shared `/tmp`. `tmp/` is gitignored.

## Releasing

Consumers follow `latest` to receive stable releases.

1. A pull request moves `## [Unreleased]` into `## vX.Y.Z — <date>` in
   `CHANGELOG.md`, without editing the entries, and moves the README to the
   new version: the `Release:` badge under the title. `tests/readme-version.sh` checks
   that the badge names the newest release in `CHANGELOG.md` and that the
   quickstart follows `latest`.
2. Once it is merged and `ci-ok` is green on `main`, tag the merge commit
   `vX.Y.Z` and push the tag. A version-tag push runs the full CI pipeline;
   after `ci-ok` succeeds, its `release` job publishes a GitHub Release with
   that tagged commit's matching CHANGELOG section. Verify that job and the
   published release before reporting success. Retries preserve an existing
   published release. After publication the job advances the `latest` Git tag
   if its current version is the same or older. Verify the decision in the
   same job log. Use a version tag to reproduce an older run. The pre-push
   guard refuses a version tag whose CHANGELOG section is missing.

Semver, with breaking changes allowed in a minor version until 1.0. A change
a consumer must act on (a renamed task, a config key, a new host requirement)
is a minor bump; fixes behind the same contract are a patch.
