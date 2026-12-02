#!/usr/bin/env bash
#
# tool-object.sh -- scripts/tool-object.sh: one key for one input everywhere; mounted,
# restored or built, and which; publishing only from a trusted build; and a broken,
# half-written, wrong-key or tampered object refused with the recipe run instead.
# Stub recipes, no server, no root.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox

tool="$REPO/scripts/tool-object.sh"
unset GITHUB_EVENT_NAME GITHUB_REF TOOL_OBJECT_PUBLISH TOOL_OBJECT_MOUNT_COMMAND
export TOOL_OBJECT_OS=debian-13 TOOL_OBJECT_ARCH=x86_64
export TOOL_OBJECT_MOUNTS="${SANDBOX:?}/mounts" TOOL_OBJECT_CACHE="${SANDBOX:?}/cache"
mkdir -p "$TOOL_OBJECT_MOUNTS"

mkdir "$SANDBOX/r" && printf 'a b\n' > "$SANDBOX/r/list.txt"
cat > "$SANDBOX/r/tool.sh" <<'R'
# tool-object: name stub
# tool-object: version stub 1.0
# tool-object: file list.txt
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

bash "$tool" put "$recipe" "$SANDBOX/d1" >/dev/null 2>&1
check_eq "$?" 1 "nothing is published without TOOL_OBJECT_PUBLISH"
out="$(TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=pull_request bash "$tool" put "$recipe" "$SANDBOX/d1" 2>&1)"
check_contains "$out" "pull request" "a pull request never publishes"
out="$(TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/topic bash "$tool" put "$recipe" "$SANDBOX/d1" 2>&1)"
check_contains "$out" "is not main" "nor does a branch"
check_eq "$([ -e "$TOOL_OBJECT_CACHE/$base" ] && echo there || echo none)" none "and nothing was written for them"
out="$(TOOL_OBJECT_PUBLISH=1 GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main bash "$tool" put "$recipe" "$SANDBOX/d1" 2>&1)"
check_contains "$out" "published, wrote" "main publishes"
check_eq "$(find "$TOOL_OBJECT_CACHE" -mindepth 1 -maxdepth 1)" "$TOOL_OBJECT_CACHE/$base" "leaving the object and no temporary name"
seal="$(cat "$TOOL_OBJECT_CACHE/$base/seal")"
printf 'other\n' > "$SANDBOX/d1/list.txt"
out="$(TOOL_OBJECT_PUBLISH=1 bash "$tool" put "$recipe" "$SANDBOX/d1" 2>&1)"
check_contains "$out" "already published, left as it is" "a key is never overwritten"
check_eq "$(cat "$TOOL_OBJECT_CACHE/$base/seal")" "$seal" "and its seal is what it was"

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
printf '1 %s x\n' "${base%?}z" > "$object/seal"; fault wrong-key "sealed for another key"
printf '0 %s x\n' "$base" > "$object/seal"; fault old-format "format '0'"
printf 'garbage' > "$object/tree.tar"; fault broken "does not unpack"
mkdir "$SANDBOX/evil" && tar -xf "$keep/tree.tar" -C "$SANDBOX/evil" && printf '#!/bin/sh\necho evil\n' > "$SANDBOX/evil/bin/tool"
tar -cf "$object/tree.tar" -C "$SANDBOX/evil" .; fault tampered "not the sealed ones"
cp "$SANDBOX/d2/bin/tool" "$SANDBOX/evil/bin/tool"; chmod a-x "$SANDBOX/evil/bin/tool"
tar -cf "$object/tree.tar" -C "$SANDBOX/evil" .; fault mode-changed "not the sealed ones"

# A mounted folder: used as it is, nothing written; refused when this job can write it.
mounted="$TOOL_OBJECT_MOUNTS/$base"
mkdir -p "$mounted/tree" && tar -xf "$keep/tree.tar" -C "$mounted/tree"
cp "$keep/seal" "$mounted/seal"
out="$(get "$SANDBOX/m1")"
check_contains "$out" "this job can write to it" "a writable mount is not trusted"
check_contains "$out" "restored from the cache" "and the cache answers instead"
if [ "$(id -u)" != 0 ]; then
    chmod -R a-w "$mounted"
    before="$(builds)"
    out="$(get "$SANDBOX/m2")"
    check_contains "$out" "mounted from $mounted, wrote 0 bytes" "a read-only mount is used where it is"
    check_eq "$([ -L "$SANDBOX/m2" ] && "$SANDBOX/m2/bin/alias"):$(builds)" "tool:$before" "through a link, with no build"
    chmod -R u+w "$mounted"; echo x >> "$mounted/tree/list.txt"; chmod -R a-w "$mounted"
    out="$(get "$SANDBOX/m3")"
    check_contains "$out" "not the sealed ones" "a tampered mount is refused"
    chmod -R u+w "$mounted"
fi
mv "$mounted" "$SANDBOX/mounted.aside"

# A mounted image, with the mounting stubbed.
image="$TOOL_OBJECT_MOUNTS/$base.squashfs"
printf 'image\n' > "$image"
printf '1 %s %s\n' "$base" "$(hash_of "$image")" > "$TOOL_OBJECT_MOUNTS/$base.seal"
printf '#!/bin/sh\necho mounted > "$2/marker"\n' > "$SANDBOX/mounter" && chmod +x "$SANDBOX/mounter"
out="$(TOOL_OBJECT_MOUNT_COMMAND="$SANDBOX/mounter" get "$SANDBOX/i1")"
check_contains "$out" "mounted from $image, wrote 0 bytes" "an image is mounted"
echo x >> "$image"
out="$(TOOL_OBJECT_MOUNT_COMMAND="$SANDBOX/mounter" get "$SANDBOX/i2")"
check_contains "$out" "not the sealed image" "a changed image is not mounted"

# A publisher that died half way (its temporary directory), and a name holding no seal
# (a copy cut short): neither stands in the way of the next publisher.
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache2"
mkdir -p "$TOOL_OBJECT_CACHE/.publishing-$base.dead" "$TOOL_OBJECT_CACHE/$base"
echo half > "$TOOL_OBJECT_CACHE/$base/tree.tar"
out="$(TOOL_OBJECT_PUBLISH=1 bash "$tool" put "$recipe" "$SANDBOX/d2" 2>&1)"
check_contains "$out" "published, wrote" "a dead publisher's leavings do not block the next"
check_eq "$(find "$TOOL_OBJECT_CACHE/$base" -mindepth 1 | LC_ALL=C sort | sed 's|.*/||' | tr '\n' ' ')" "seal tree.tar " "and the object is whole, with nothing inside it but its two files"
check_contains "$(get "$SANDBOX/d3")" "restored from the cache" "which the next reader restores"

# Two publishers at once: one wins, both succeed, the object is whole.
export TOOL_OBJECT_CACHE="${SANDBOX:?}/cache3"
for n in 1 2 3 4; do TOOL_OBJECT_PUBLISH=1 bash "$tool" put "$recipe" "$SANDBOX/d2" > "$SANDBOX/pub.$n" 2>&1 & done
failed=0
for job in $(jobs -p); do wait "$job" || failed=$((failed + 1)); done
check_eq "$failed" 0 "four publishers at once all succeed"
check_eq "$(find "$TOOL_OBJECT_CACHE/$base" -mindepth 1 | LC_ALL=C sort | sed 's|.*/||' | tr '\n' ' ')" "seal tree.tar " "and leave one whole object"
check_contains "$(get "$SANDBOX/d4")" "restored from the cache" "that restores"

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
