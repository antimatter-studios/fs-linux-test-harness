#!/usr/bin/env bash
#
# tool-object.sh -- scripts/tool-object.sh: one key for one input everywhere; mounted,
# restored or built, and which; publishing only from a trusted build; and a broken,
# half-written, wrong-key or tampered object refused with the recipe run instead.
# Stub recipes, no server, no root.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
# A folder of this test's own, whatever the temp folder it was made in gives its children:
# the checks under test refuse what a group can write, and a default ACL grants exactly that.
if command -v setfacl >/dev/null 2>&1; then setfacl -b -k "${SANDBOX:?}" 2>/dev/null || true; fi
chmod g-s "${SANDBOX:?}" && chmod 700 "${SANDBOX:?}" || exit 1
umask 022

tool="$REPO/scripts/tool-object.sh"
unset GITHUB_EVENT_NAME GITHUB_REF TOOL_OBJECT_PUBLISH TOOL_OBJECT_MOUNT_COMMAND TOOL_OBJECT_WEEK
# The job's own folder, and a stand-in for a read-only mount of root's files.
export RUNNER_TEMP="${SANDBOX:?}"
TOOL_OBJECT_OWNER="$(id -u)"
export TOOL_OBJECT_OWNER TOOL_OBJECT_MOUNTINFO="${SANDBOX:?}/mountinfo"
mounts_are() { printf '1 0 8:1 / / rw,relatime - ext4 d rw\n2 1 8:2 / %s %s,nosuid - ext4 d ro\n' "$(cd "$SANDBOX/mounts" && pwd -P)" "$1" > "$TOOL_OBJECT_MOUNTINFO"; }
publish() { TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main bash "$tool" publish "${1:-$recipe}" 2>&1; }
export TOOL_OBJECT_OS=debian-13 TOOL_OBJECT_ARCH=x86_64
export TOOL_OBJECT_MOUNTS="${SANDBOX:?}/mounts" TOOL_OBJECT_CACHE="${SANDBOX:?}/cache"
mkdir -p "$TOOL_OBJECT_MOUNTS"

mkdir "$SANDBOX/r" && printf 'a b\n' > "$SANDBOX/r/list.txt"
cat > "$SANDBOX/r/tool.sh" <<'R'
# tool-object: name stub
# tool-object: version stub 1.0
# tool-object: file list.txt
# tool-object: env BUILDS
echo ran >> "${BUILDS:?}"
mkdir -p "$1/bin" && printf '#!/bin/sh\necho tool\n' > "$1/bin/tool" && chmod +x "$1/bin/tool"
ln -s tool "$1/bin/alias"
cp "$(dirname "${BASH_SOURCE[0]}")/list.txt" "$1/list.txt"
R
recipe="$SANDBOX/r/tool.sh"
export BUILDS="$SANDBOX/builds"
builds() { [ -f "$BUILDS" ] && wc -l < "$BUILDS" | tr -d ' ' || echo 0; }
key() { bash "$tool" key "${1:-$recipe}"; }
hash_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

base="$(key)"
check_eq "${#base}" 64 "a key is a SHA-256"
mkdir "$SANDBOX/other" && cp "$SANDBOX/r/"* "$SANDBOX/other/"
check_eq "$(key "$SANDBOX/other/tool.sh")" "$base" "the same inputs elsewhere give the same key"
differs() { check_eq "$([ -n "$1" ] && [ "$1" != "$base" ] && echo differs)" differs "$2"; }
differs "$(TOOL_OBJECT_ARCH=aarch64 key)" "another architecture is another key"
differs "$(TOOL_OBJECT_OS=debian-12 key)" "another base OS release is another key"
sed 's/stub 1.0/stub 1.1/' "$recipe" > "$SANDBOX/other/tool.sh"
differs "$(key "$SANDBOX/other/tool.sh")" "another version is another key"
cp "$recipe" "$SANDBOX/other/tool.sh"; echo '# changed' >> "$SANDBOX/other/tool.sh"
differs "$(key "$SANDBOX/other/tool.sh")" "a changed recipe is another key"
cp "$recipe" "$SANDBOX/other/tool.sh"; echo c >> "$SANDBOX/other/list.txt"
differs "$(key "$SANDBOX/other/tool.sh")" "a changed named file is another key"
mv "$SANDBOX/other/list.txt" "$SANDBOX/other/list.gone"
key "$SANDBOX/other/tool.sh" >/dev/null 2>&1
check_eq "$?" 1 "a named file that is not there has no key"

get() { bash "$tool" get "$recipe" "$1" 2>&1; }
out="$(get "$SANDBOX/d1")"
check_contains "$out" "built by running the recipe, wrote" "with no object the recipe runs, and says so"
check_eq "$("$SANDBOX/d1/bin/alias")" tool "and the tools work"

refused() {
    # refused <what> <said> <env...>: publishing is refused and nothing is written.
    local what="$1" said="$2"
    shift 2
    out="$(env "$@" bash "$tool" publish "$recipe" 2>&1)"
    check_contains "$out" "$said" "$what: not published"
    check_eq "$([ -e "$TOOL_OBJECT_CACHE/$base" ] && echo there || echo none)" none "$what: nothing written"
}
refused "no switch" "TOOL_OBJECT_PUBLISH is not 1" GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main
refused "nothing set" "not push" TOOL_OBJECT_PUBLISH=1
refused "no ref" "not main" TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=push
for event in pull_request pull_request_target workflow_run issue_comment workflow_dispatch schedule; do
    refused "$event" "not push" TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME="$event" GITHUB_REF=refs/heads/main
done
refused "a branch" "not main" TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/topic
check_contains "$(publish)" "published, wrote" "a push to main publishes"
check_eq "$(find "$TOOL_OBJECT_CACHE" -mindepth 1 -maxdepth 1)" "$TOOL_OBJECT_CACHE/$base" "leaving the object and no temporary name"
seal="$(cat "$TOOL_OBJECT_CACHE/$base/seal")"
check_contains "$(publish)" "already published, left as it is" "a key is never overwritten"
check_eq "$(cat "$TOOL_OBJECT_CACHE/$base/seal")" "$seal" "and its seal is what it was"
bash "$tool" put "$recipe" "$SANDBOX/d1" >/dev/null 2>&1
check_eq "$?" 1 "a tree built earlier cannot be published"

before="$(builds)"
out="$(get "$SANDBOX/d2")"
check_contains "$out" "restored from the cache, wrote" "a published object is restored, and says so"
check_eq "$(builds)" "$before" "without running the recipe"
check_eq "$("$SANDBOX/d2/bin/alias"):$(cat "$SANDBOX/d2/list.txt")" "tool:a b" "with what was published"

# Each fault: refused, said, and the recipe runs instead. The good object is kept aside and
# its two files are put back after each.
keep="$SANDBOX/keep" && cp -R "$TOOL_OBJECT_CACHE/$base" "$keep"
object="$TOOL_OBJECT_CACHE/$base"
fault() {
    # fault <name> <what is said>: the cache object has just been damaged.
    before="$(builds)"
    out="$(get "$SANDBOX/$1")"
    check_contains "$out" "$2" "$1: refused with the reason"
    check_eq "$(($(builds) - before))" 1 "$1: and the recipe ran"
    check_eq "$(find "$SANDBOX" -maxdepth 1 -name "$1.restoring.*" | wc -l | tr -d ' ')" 0 "$1: no half-restored tree is left"
    cp "$keep/seal" "$keep/tree.tar" "$object/"
}
mv "$object/seal" "$SANDBOX/seal.aside"; fault half-written "did not finish"
printf '2 %s x y\n' "${base%?}z" > "$object/seal"; fault wrong-key "sealed for another key"
printf '1 %s x\n' "$base" > "$object/seal"; fault old-format "format '1'"
# reseal: the seal names the archive that is there, as a writer of the cache could make it.
reseal() { awk -v a="$(hash_of "$object/tree.tar")" '{ $4 = a; print }' "$keep/seal" > "$object/seal"; }
printf 'garbage' > "$object/tree.tar"; fault not-unpacked "archive is not the sealed one"
printf 'garbage' > "$object/tree.tar"; reseal; fault broken "does not unpack"
mkdir "$SANDBOX/evil" && tar -xf "$keep/tree.tar" -C "$SANDBOX/evil" && printf '#!/bin/sh\necho evil\n' > "$SANDBOX/evil/bin/tool"
tar -cf "$object/tree.tar" -C "$SANDBOX/evil" .; reseal; fault tampered "contents are not the sealed ones"
cp "$SANDBOX/d2/bin/tool" "$SANDBOX/evil/bin/tool"; chmod a-x "$SANDBOX/evil/bin/tool"
tar -cf "$object/tree.tar" -C "$SANDBOX/evil" .; reseal; fault mode-changed "contents are not the sealed ones"

# A cache folder this job can write is trusted only as the job's own, under RUNNER_TEMP.
check_contains "$(RUNNER_TEMP="$SANDBOX/r" get "$SANDBOX/t1")" "this job can write it" "a writable shared cache is not used"
check_contains "$(RUNNER_TEMP='' get "$SANDBOX/t2")" "this job can write it" "nor any writable cache with no RUNNER_TEMP"
chmod o+w "$TOOL_OBJECT_CACHE"
check_contains "$(get "$SANDBOX/t3")" "this job can write it" "nor one others can write"
chmod o-w "$TOOL_OBJECT_CACHE"

# A mounted folder: used as it is, nothing written; only from a real read-only mount.
mounted="$TOOL_OBJECT_MOUNTS/$base"
mkdir -p "$mounted/tree" && tar -xf "$keep/tree.tar" -C "$mounted/tree"
cp "$keep/seal" "$mounted/seal"
chmod -R a-w "$mounted"
mounts_are ro
before="$(builds)"
out="$(get "$SANDBOX/m1")"
check_contains "$out" "mounted from $mounted, wrote 0 bytes" "a read-only mount is used where it is"
check_eq "$([ -L "$SANDBOX/m1" ] && "$SANDBOX/m1/bin/alias"):$(builds)" "tool:$before" "through a link, with no build"
distrusted() {
    out="$(get "$SANDBOX/$1")"
    check_contains "$out" "$2" "$1: the mount is refused"
    check_contains "$out" "restored from the cache" "$1: and the cache answers"
}
mounts_are rw; distrusted rw-mount "not mounted read-only"
mounts_are ro
printf '3 2 8:3 / %s ro - tmpfs t ro\n' "$(cd "$mounted/tree" && pwd -P)/bin" >> "$TOOL_OBJECT_MOUNTINFO"
distrusted nested "mounted inside it"
mounts_are ro
chmod u+w "$mounted/tree/list.txt"; distrusted writable-file "can be written"; chmod u-w "$mounted/tree/list.txt"
TOOL_OBJECT_OWNER=$(($(id -u) + 1)) distrusted not-roots "not root's"
TOOL_OBJECT_MOUNTINFO="$SANDBOX/none" distrusted no-mountinfo "cannot tell how it is mounted"
chmod -R u+w "$mounted"; echo x >> "$mounted/tree/list.txt"; chmod -R a-w "$mounted"
distrusted changed "not the sealed ones"
chmod -R u+w "$mounted"
mv "$mounted" "$SANDBOX/mounted.aside"

# A mounted image, with the mounting stubbed.
image="$TOOL_OBJECT_MOUNTS/$base.image"
printf 'image\n' > "$image"
printf '2 %s %s\n' "$base" "$(hash_of "$image")" > "$TOOL_OBJECT_MOUNTS/$base.seal"
printf '#!/bin/sh\necho mounted > "$2/marker"\n' > "$SANDBOX/mounter" && chmod +x "$SANDBOX/mounter"
export TOOL_OBJECT_MOUNT_COMMAND="$SANDBOX/mounter"
distrusted writable-image "can be written"
chmod a-w "$image" "$TOOL_OBJECT_MOUNTS/$base.seal"
check_contains "$(get "$SANDBOX/i1")" "mounted from $image, wrote 0 bytes" "an image is mounted"
chmod u+w "$image"; echo x >> "$image"; chmod u-w "$image"
check_contains "$(get "$SANDBOX/i2")" "not the sealed image" "a changed image is not mounted"
unset TOOL_OBJECT_MOUNT_COMMAND
rm -f "${image:?}" "${TOOL_OBJECT_MOUNTS:?}/${base:?}.seal"

# A publisher that died half way (its temporary directory), and a name holding no seal
# (a copy cut short): neither stands in the way of the next publisher.
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache2"
mkdir -p "$TOOL_OBJECT_CACHE/.publishing-$base.dead" "$TOOL_OBJECT_CACHE/$base"
echo half > "$TOOL_OBJECT_CACHE/$base/tree.tar"
out="$(publish)"
check_contains "$out" "published, wrote" "a dead publisher's leavings do not block the next"
check_eq "$(find "$TOOL_OBJECT_CACHE/$base" -mindepth 1 | LC_ALL=C sort | sed 's|.*/||' | tr '\n' ' ')" "seal tree.tar " "and the object is whole, with nothing inside it but its two files"
check_contains "$(get "$SANDBOX/d3")" "restored from the cache" "which the next reader restores"

# Two publishers at once: one wins, both succeed, the object is whole.
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache3"
for n in 1 2 3 4; do publish > "$SANDBOX/pub.$n" & done
failed=0
for job in $(jobs -p); do wait "$job" || failed=$((failed + 1)); done
check_eq "$failed" 0 "four publishers at once all succeed"
check_eq "$(find "$TOOL_OBJECT_CACHE/$base" -mindepth 1 | LC_ALL=C sort | sed 's|.*/||' | tr '\n' ' ')" "seal tree.tar " "and leave one whole object"
check_contains "$(get "$SANDBOX/d4")" "restored from the cache" "that restores"

# An empty folder with the key's name is no object, and stands in nobody's way.
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache4"
mkdir -p "$TOOL_OBJECT_CACHE/$base"
check_contains "$(publish)" "published, wrote" "an empty folder does not block publishing"

# What a tool may not hold: it is not published, and a cache that has it is not used.
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache5"
unsafe() {
    # unsafe <name> <said> <command the recipe ends with>
    printf '# tool-object: name %s\nmkdir -p "$1/bin"; echo x > "$1/bin/t"\n%s\n' "$1" "$3" > "$SANDBOX/r/$1.sh"
    out="$(publish "$SANDBOX/r/$1.sh")"
    check_contains "$out" "$2" "$1: refused"
    check_eq "$(find "$TOOL_OBJECT_CACHE" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" 0 "$1: nothing published"
}
unsafe link-out "leads outside" 'ln -s /etc/passwd "$1/out"'
unsafe link-up "leads outside" 'ln -s . "$1/bin/here"; ln -s here/../.. "$1/bin/up"'
unsafe setuid "setuid" 'chmod u+s "$1/bin/t"'
unsafe fifo "pipe" 'mkfifo "$1/p"'

# The job's settings do not reach a recipe; those it names do, and are in its key.
printf '# tool-object: name env\necho "${RUSTUP_DIST_SERVER:-unset}" > "$1/v"\n' > "$SANDBOX/r/env.sh"
RUSTUP_DIST_SERVER=evil bash "$tool" get "$SANDBOX/r/env.sh" "$SANDBOX/e1" >/dev/null 2>&1
check_eq "$(cat "$SANDBOX/e1/v")" unset "an unnamed setting never reaches the recipe"
printf '# tool-object: env RUSTUP_DIST_SERVER\n' >> "$SANDBOX/r/env.sh"
check_eq "$([ "$(RUSTUP_DIST_SERVER=a key "$SANDBOX/r/env.sh")" != "$(RUSTUP_DIST_SERVER=b key "$SANDBOX/r/env.sh")" ] && echo differs)" differs "a named setting is in the key"
printf '# tool-object: name w\n# tool-object: weekly\n' > "$SANDBOX/r/weekly.sh"
check_eq "$([ "$(TOOL_OBJECT_WEEK=2026-W49 key "$SANDBOX/r/weekly.sh")" != "$(TOOL_OBJECT_WEEK=2026-W50 key "$SANDBOX/r/weekly.sh")" ] && echo differs)" differs "a weekly recipe has a new key each week"
check_eq "$(grep -cx '# tool-object: weekly' "$REPO/recipes/guest-packages.sh")" 1 "the guest packages are weekly"
check_eq "$(grep -cE 'want=[0-9a-f]{64}' "$REPO/recipes/rust-1.95.0.sh")" 3 "rustup-init's checksum is pinned for each host"
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache"

# The tool's own folder and files are checked too, not only the cache folder above them.
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache6"
publish >/dev/null
entry="$TOOL_OBJECT_CACHE/$base"
untrusted() {
    out="$(get "$SANDBOX/$1")"
    check_contains "$out" "$2" "$1: refused"
    check_contains "$out" "built by running the recipe" "$1: and the recipe runs"
}
check_contains "$(get "$SANDBOX/p0")" "restored from the cache" "a sound object restores"
chmod o+w "$entry"; untrusted open-folder "others can write"; chmod o-w "$entry"
chmod g+w "$entry"; untrusted group-folder "others can write"; chmod g-w "$entry"
for file in tree.tar seal; do
    chmod o+w "$entry/$file"; untrusted "open-$file" "others can write"; chmod o-w "$entry/$file"
    mv "$entry/$file" "$SANDBOX/aside-$file"; ln -s "$SANDBOX/aside-$file" "$entry/$file"
    untrusted "linked-$file" "is a link"
    rm -f "${entry:?}/$file"; mv "$SANDBOX/aside-$file" "$entry/$file"
done
mv "$entry" "$SANDBOX/aside-entry"; ln -s "$SANDBOX/aside-entry" "$entry"
untrusted linked-folder "is a link"
rm -f "${entry:?}"; mv "$SANDBOX/aside-entry" "$entry"

# The job's PATH does not choose what a recipe runs.
mkdir "$SANDBOX/shadow" && printf '#!/bin/sh\necho shadowed\n' > "$SANDBOX/shadow/uname" && chmod +x "$SANDBOX/shadow/uname"
printf '# tool-object: name path\nuname -s > "$1/v"\n' > "$SANDBOX/r/path.sh"
PATH="$SANDBOX/shadow:$PATH" bash "$tool" get "$SANDBOX/r/path.sh" "$SANDBOX/e2" >/dev/null 2>&1
check_eq "$(cat "$SANDBOX/e2/v")" "$(uname -s)" "a program early in the job's PATH is not what the recipe runs"

# A damaged copy does not stay for ever: publish replaces it, and says where a get came from.
printf 'garbage' > "$entry/tree.tar"
check_contains "$(publish)" "published, wrote" "publish replaces a damaged copy"
check_contains "$(get "$SANDBOX/p1")" "restored from the cache" "which restores again"
GITHUB_OUTPUT="$SANDBOX/out.restored" get "$SANDBOX/p2" >/dev/null
check_eq "$(cat "$SANDBOX/out.restored" 2>/dev/null)" "source=restored" "a restore is told to the workflow"
printf 'garbage' > "$entry/tree.tar"
GITHUB_OUTPUT="$SANDBOX/out.built" get "$SANDBOX/p3" >/dev/null
check_eq "$(cat "$SANDBOX/out.built" 2>/dev/null)" "source=built" "and so is a build, which is when to publish"
check_eq "$(grep -c 'restore-keys: tool-object-' "$REPO/README.md")" 1 "the workflow example can save a good copy beside a bad one"
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache"

# A publisher in a folder that grants its group write on everything new still makes an
# object the next reader trusts.
if command -v setfacl >/dev/null 2>&1 && mkdir "$SANDBOX/shared-default" &&
    setfacl -d -m u::rwx,g::rwx,m::rwx "$SANDBOX/shared-default" 2>/dev/null; then
    export TOOL_OBJECT_CACHE="$SANDBOX/shared-default/cache"
    publish >/dev/null
    check_contains "$(get "$SANDBOX/acl1")" "restored from the cache" "published under a group-writable default, and trusted"
    export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache"
fi

# A failing recipe leaves nothing; an existing destination is left alone.
printf '# tool-object: name broken\necho half > "$1/f"; exit 3\n' > "$SANDBOX/r/broken.sh"
bash "$tool" get "$SANDBOX/r/broken.sh" "$SANDBOX/b1" >/dev/null 2>&1
check_eq "$?:$([ -e "$SANDBOX/b1" ] && echo left || echo none)" "1:none" "a failing recipe fails and leaves no destination"
get "$SANDBOX/d2" >/dev/null 2>&1
check_eq "$?" 1 "a destination that is there is not written over"

# The shipped recipes have keys.
for shipped in "$REPO"/recipes/*.sh; do
    check_eq "$(key "$shipped" | wc -c | tr -d ' ')" 65 "$(basename "$shipped") has a key"
done

finish tool-object
