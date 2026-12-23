#!/usr/bin/env bash
# A published disk transfer that is cut continues from its verified chunks
# (#441). The real curl talks to a local registry; a wrapper only points it there.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
new_sandbox
require_tool python3 "install Python 3" || finish disk-resume
require_tool curl "apt-get install curl / brew install curl" || finish disk-resume

export REGISTRY="$SANDBOX/registry"
harness="$SANDBOX/harness"
mkdir -p "$REGISTRY" "$harness/guest-disks" "$harness/vagrant/boxes" "$SANDBOX/bin"

# Six whole chunks and a short one, all different.
python3 -I - "$REGISTRY" "$harness" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

registry, harness = map(Path, sys.argv[1:])
MIB = 1 << 20
disk = b"".join(bytes([65 + n]) * MIB for n in range(6)) + b"short last chunk"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def layer(title, kind, data, digest=None):
    digest = "sha256:" + (digest or sha(data))
    (registry / digest).write_bytes(data)
    return {"annotations": {"org.opencontainers.image.title": title}, "digest": digest,
            "mediaType": "application/vnd.antimatter-studios." + kind, "size": len(data)}


(registry / "disk").write_bytes(disk)
for name, whole in (("good", sha(disk)), ("wrong-whole", "f" * 64)):
    chunks = json.dumps({
        "algorithm": "sha256", "chunk_bytes": MIB, "disk_bytes": len(disk), "disk_sha256": whole,
        "chunks": [sha(disk[at:at + MIB]) for at in range(0, len(disk), MIB)]}).encode()
    manifest = json.dumps({
        "schemaVersion": 2, "artifactType": "application/vnd.antimatter-studios.vm-disk.v1",
        "layers": [layer("disk.qcow2", "qcow2", disk, whole),
                   layer("chunks.json", "chunk-map.v1+json", chunks)]}).encode()
    digest = "sha256:" + sha(manifest)
    (registry / digest).write_bytes(manifest)
    (harness / f"guest-disks/{name}.json").write_text(json.dumps({
        "repository": "fixture/disk", "guest": "debian-12", "architecture": "x86_64",
        "virtual_size_gib": 10, "box_version": "1", "box_sha256": "b" * 64,
        "manifest_digest": digest}))
(harness / "vagrant/Vagrantfile").write_text('"debian-12" => ["cloud-image/debian-12", "1"],\n')
(harness / "vagrant/boxes/debian-12.json").write_text(json.dumps({
    "name": "cloud-image/debian-12", "versions": [{"version": "1", "providers": [{
        "name": "libvirt", "architecture": "amd64", "checksum_type": "sha256",
        "checksum": "b" * 64}]}]}))
PY

# The registry. Each case has a repository of its own, so the cases run at once.
# $REGISTRY/<case>/plan holds one word per disk request, in order, and the last
# one repeats; $REGISTRY/<case>/log gets the Range each asked for ("-" for none).
#   cut      honours the range, then closes 2.5 chunks into the answer
#   serve    honours the range
#   ignore   answers 200 with the whole disk whatever was asked
#   changed  honours the range, from a file whose every byte differs
#   shorter  answers 416, as for a file that now ends before the range
#   busy     answers 503
#   corrupt  honours the range, with a wrong byte in chunk 3
cat > "$SANDBOX/registry.py" <<'PY'
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import sys

registry = Path(os.environ["REGISTRY"])
MIB = 1 << 20


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def answer(self, status, body, headers=(), send=None):
        self.send_response(status)
        for header in headers:
            self.send_header(*header)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            self.wfile.write(body[:send])
        except OSError:
            pass  # the client refused the rest

    def do_GET(self):
        if self.path.startswith("/token"):
            return self.answer(200, json.dumps({"token": "fixture-token"}).encode())
        body = (registry / self.path.rsplit("/", 1)[1]).read_bytes()
        disk = (registry / "disk").read_bytes()
        if body != disk:
            return self.answer(200, body)
        asked = self.headers.get("Range")
        case = registry / self.path.split("/")[3]  # /v2/fixture/<case>/blobs/<digest>
        with (case / "log").open("a") as log:
            log.write((asked or "-") + "\n")
        plan = (case / "plan").read_text().split()
        step = plan[0]
        (case / "plan").write_text(" ".join(plan[1:] or plan))
        if step == "busy":
            return self.answer(503, b"")
        if step == "shorter":
            return self.answer(416, b"", [("Content-Range", "bytes */1")])
        if step == "changed":
            body = bytes(MIB) * 6 + b"other last chunk"
        if step == "corrupt":
            body = body[:3 * MIB] + b"!" + body[3 * MIB + 1:]
        send = 5 * MIB // 2 if step == "cut" else None
        if step == "ignore" or not asked:
            return self.answer(200, body, send=send)
        start = int(asked[len("bytes="):].split("-")[0])
        return self.answer(206, body[start:], [
            ("Content-Range", f"bytes {start}-{len(body) - 1}/{len(body)}")], send)


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()
PY
python3 -I "$SANDBOX/registry.py" "$SANDBOX/port" 2> "$SANDBOX/registry-err" & server=$!
for _ in $(seq 100); do [ -s "$SANDBOX/port" ] && break; sleep 0.1; done
if [ ! -s "$SANDBOX/port" ]; then
    bad "the local registry did not start: $(cat "$SANDBOX/registry-err")"
    finish disk-resume
fi

real_curl="$(command -v curl)"
cat > "$SANDBOX/bin/curl" <<STUB
#!/usr/bin/env bash
args=()
for arg in "\$@"; do
    case "\$arg" in
        =https) arg='=http' ;;
        https://ghcr.io/*) arg="http://127.0.0.1:$(cat "$SANDBOX/port")/\${arg#https://ghcr.io/}" ;;
    esac
    args+=("\$arg")
done
exec "$real_curl" "\${args[@]}"
STUB
cat > "$SANDBOX/bin/qemu-img" <<'STUB'
#!/bin/sh
echo '{"format":"qcow2","virtual-size":10737418240}'
STUB
chmod +x "$SANDBOX/bin/curl" "$SANDBOX/bin/qemu-img"
export PATH="$SANDBOX/bin:$PATH"

# fetch <case> <plan> [good|wrong-whole]: leaves its answers in $REGISTRY/<case>.
fetch() {
    local dir="$REGISTRY/$1" pin="$harness/guest-disks/case-$1.json" rc=0
    mkdir -p "$dir"
    printf '%s' "$2" > "$dir/plan"
    : > "$dir/log"
    sed "s|fixture/disk|fixture/$1|" "$harness/guest-disks/${3:-good}.json" > "$pin"
    python3 -I "$REPO/scripts/published-disk.py" guest "$pin" "$SANDBOX/$1" \
        debian-12 x86_64 10G > "$dir/out" 2> "$dir/err" || rc=$?
    echo "$rc" > "$dir/rc"
}
# answers <case>: its status in $rc, stdout in $got, stderr in $err, and the
# ranges the registry was asked for in $asked.
answers() {
    rc="$(cat "$REGISTRY/$1/rc")"
    got="$(cat "$REGISTRY/$1/out")"
    err="$(cat "$REGISTRY/$1/err")"
    asked="$(tr '\n' ' ' < "$REGISTRY/$1/log")"
}
whole() {
    check_eq "$rc" 0 "$1: the download succeeds ($err)"
    check_eq "$(cmp "$got" "$REGISTRY/disk" 2>&1; echo $?)" 0 "$1: the disk is complete and correct"
}
refused() {
    check_eq "$rc" 1 "$1: the disk is refused"
    check_contains "$err" "$2" "$1: the failure says why"
    check_eq "$(find "$SANDBOX/$3" -type f ! -name '*.lock')" "" "$1: nothing is left to resume or use"
}
export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1

pids=()
fetch cut "cut serve" & pids+=("$!")
fetch cut-twice "cut cut serve" & pids+=("$!")
fetch busy "cut busy serve" & pids+=("$!")
fetch ignore "cut ignore" & pids+=("$!")
fetch changed "cut changed serve" & pids+=("$!")
fetch shorter "cut shorter serve" & pids+=("$!")
fetch corrupt "cut corrupt" & pids+=("$!")
fetch wrong-whole "cut serve" wrong-whole & pids+=("$!")
wait "${pids[@]}"

answers cut
whole "a cut transfer"
check_eq "$asked" "- bytes=2097152- " "a cut transfer: the next attempt asks only for the missing bytes"
check_eq "$(grep -cE 'curl exit 18, endpoint 127\.0\.0\.1, .*after [0-9]+ s' <<<"$err")" 1 \
    "a cut transfer: the log names the endpoint and the time the attempt took ($err)"

answers cut-twice
whole "two cuts"
check_eq "$asked" "- bytes=2097152- bytes=4194304- " "two cuts: each attempt continues from the last"

answers busy
whole "a server error on the resumed request"
check_eq "$asked" "- bytes=2097152- bytes=2097152- " "a server error on the resumed request: the verified chunks are kept"

answers ignore
whole "a server that ignores ranges"
check_eq "$asked" "- bytes=2097152- " "a server that ignores ranges: its whole answer is used as it is"

answers changed
whole "a remote file that changed"
check_eq "$asked" "- bytes=2097152- - " "a remote file that changed: the disk is fetched again from its first byte"

answers shorter
whole "a remote file that is now shorter"
check_eq "$asked" "- bytes=2097152- - " "a remote file that is now shorter: the disk is fetched again from its first byte"

answers corrupt
refused "a resumed disk with a wrong chunk" "disk chunk 3 digest mismatch" corrupt
check_eq "$asked" "- bytes=2097152- - " "a resumed disk with a wrong chunk: one whole transfer decides"
fetch corrupt "serve"
answers corrupt
whole "the run after a refused disk"
check_eq "$asked" "- " "the run after a refused disk: it starts from the first byte"

answers wrong-whole
refused "a resumed disk with a wrong whole digest" "whole disk digest mismatch" wrong-whole
check_eq "$asked" "- bytes=2097152- " "a resumed disk with a wrong whole digest: the resumed file is what was checked"

kill "$server" 2>/dev/null
wait "$server" 2>/dev/null
finish disk-resume
