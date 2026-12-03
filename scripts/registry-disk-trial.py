"""One-off probe of a deterministic 3 MiB OCI disk layer."""

import base64
import hashlib
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, ProxyHandler, Request, build_opener

REPO = "antimatter-studios/fs-linux-test-harness-trial-disk"
BLOCK = 64 * 1024
SIZE = 3 * 1024 * 1024
GHCR = "https://ghcr.io"
REPORT_HEADERS = (
    "Content-Range", "Content-Length", "Accept-Ranges", "Docker-Content-Digest",
    "Docker-Distribution-Api-Version", "Age", "Via", "X-Cache", "Server",
)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def generate():
    data = hashlib.shake_256(b"fs-linux-test-harness synthetic trial disk v1").digest(SIZE)
    Path("trial.raw").write_bytes(data)
    blocks = [sha(data[i:i + BLOCK]) for i in range(0, SIZE, BLOCK)]
    layer = f"sha256:{sha(data)}"
    print(f"disk_bytes={SIZE} block_bytes={BLOCK} layer={layer}")
    with open(os.environ["GITHUB_OUTPUT"], "a") as out:
        print(f"layer={layer}", f"blocks={','.join(blocks)}", sep="\n", file=out)


class SafeRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        source, target = urlsplit(req.full_url), urlsplit(newurl)
        if source.scheme != "https" or target.scheme != "https":
            raise ValueError("unexpected registry redirect scheme")
        print(f"redirect status={code} from={source.hostname} to={target.hostname}")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


OPENER = build_opener(ProxyHandler({}), SafeRedirect())


def open_request(url, headers):
    request = Request(url, headers={"Accept-Encoding": "identity", **headers})
    # urllib drops unredirected headers when following a signed blob URL.
    if "Authorization" in headers:
        request.remove_header("Authorization")
        request.add_unredirected_header("Authorization", headers["Authorization"])
    try:
        return OPENER.open(request, timeout=15)
    except HTTPError as response:
        return response


def counters():
    with open("/proc/self/io") as source:
        values = dict(line.split() for line in source)
    return {key: int(values[f"{key}:"]) for key in ("rchar", "wchar", "write_bytes")}


def probe(label, url, layer, blocks, index=None, fill=False, bearer=None):
    before = counters()
    started = time.monotonic()
    received = 0
    headers = {}
    if bearer:
        headers["Authorization"] = f"Bearer {bearer}"
    if index is not None:
        start = index * BLOCK
        interval = f"{start}-{start + BLOCK - 1}"
        headers["Range"] = f"bytes={interval}"
    try:
        with open_request(url, headers) as response:
            header_ms = round((time.monotonic() - started) * 1000, 2)
            observed = {key: response.headers[key] for key in REPORT_HEADERS if key in response.headers}
            print(f"{label} host={urlsplit(response.url).hostname} status={response.status} "
                  f"header_ms={header_ms} headers={json.dumps(observed)}")
            if response.status == 200 and (index is None or fill):
                digest = hashlib.sha256()
                while received <= SIZE:
                    block = response.read(min(BLOCK, SIZE + 1 - received))
                    if not block:
                        break
                    digest.update(block)
                    received += len(block)
                if received != SIZE or f"sha256:{digest.hexdigest()}" != layer:
                    return "whole-digest-rejected"
                return "range-ignored-full-verified" if index is not None else "full-verified"
            if response.status == 200 and index is not None:
                return "range-ignored-rejected"
            if response.status != 206 or index is None:
                return f"http-{response.status}"
            if response.headers.get("Content-Range") != f"bytes {interval}/{SIZE}":
                return "content-range-rejected"
            if response.headers.get("Content-Encoding", "identity") != "identity":
                return "content-encoding-rejected"
            data = response.read(BLOCK + 1)
            received = len(data)
            if received != BLOCK or sha(data) != blocks[index]:
                return "block-digest-rejected"
            return "block-verified"
    except (OSError, ValueError) as error:
        # Never log exception strings containing signed redirect URLs.
        print(f"{label} transport_error={type(error).__name__}")
        return "transport-error"
    finally:
        after = counters()
        elapsed = round((time.monotonic() - started) * 1000, 2)
        delta = {key: after[key] - before[key] for key in before}
        print(f"{label} body_bytes={received} elapsed_ms={elapsed} io_delta={json.dumps(delta)}")


def token(authenticated):
    query = urlencode({"service": "ghcr.io", "scope": f"repository:{REPO}:pull"})
    headers = {}
    if authenticated:
        raw = f"{os.environ['GITHUB_ACTOR']}:{os.environ['GHCR_TOKEN']}".encode()
        headers["Authorization"] = f"Basic {base64.b64encode(raw).decode()}"
    try:
        with open_request(f"{GHCR}/token?{query}", headers) as response:
            print(f"ghcr_token authenticated={authenticated} status={response.status}")
            if response.status == 200:
                return json.load(response)["token"]
    except (URLError, OSError, ValueError) as error:
        print(f"ghcr_token transport_error={type(error).__name__}")
    return None


class FaultServer(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path == "/bad-block":
            body = bytes(BLOCK)
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {BLOCK}-{2 * BLOCK - 1}/{SIZE}")
        else:
            body = bytes(SIZE)
            self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass


def fault_checks(layer, blocks):
    with ThreadingHTTPServer(("127.0.0.1", 0), FaultServer) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            local = f"http://127.0.0.1:{server.server_port}"
            cases = [
                ("ignored-range", 1, "range-ignored-rejected"),
                ("bad-block", 1, "block-digest-rejected"),
                ("bad-whole", None, "whole-digest-rejected"),
            ]
            for name, index, expected in cases:
                actual = probe(name, f"{local}/{name}", layer, blocks, index)
                print(f"{name} result={actual}")
                if actual != expected:
                    raise RuntimeError(f"{name}: expected {expected}")
        finally:
            server.shutdown()
            worker.join()


def run(phase):
    layer = os.environ["LAYER"]
    blocks = Path(".github/workflows/registry-disk-trial.sha256").read_text().splitlines()
    path = f"/v2/{REPO}/blobs/{layer}"
    mirror = os.environ["MIRROR"] + path
    if phase == "cold":
        fault_checks(layer, blocks)
        result = probe("mirror-first-range", mirror, layer, blocks, 1, fill=True)
        print(f"mirror-first-range result={result}")
        mirror_full = result == "range-ignored-full-verified"
        if result == "block-verified":
            result = probe("mirror-full", mirror, layer, blocks)
            print(f"mirror-full result={result}")
            mirror_full = result == "full-verified"
    else:
        mirror_full = True

    mirror_ok = []
    for index in (1, len(blocks) - 1):
        label = f"mirror-block-{index}"
        result = probe(label, mirror, layer, blocks, index)
        print(f"{label} result={result}")
        mirror_ok.append(result == "block-verified")
    if mirror_full and all(mirror_ok):
        return 0

    # Measure direct GHCR independently when the mirror route fails.
    direct = GHCR + path
    bearer = token(False)
    result = "no-anonymous-token"
    if bearer:
        result = probe("ghcr-anonymous-range", direct, layer, blocks, 1, bearer=bearer)
        print(f"ghcr-anonymous-range result={result}")
    if result != "block-verified":
        bearer = token(True)
        if not bearer:
            return 1
        result = probe("ghcr-authenticated-range", direct, layer, blocks, 1, bearer=bearer)
        print(f"ghcr-authenticated-range result={result}")
    if phase == "cold" and result == "block-verified":
        result = probe("ghcr-full", direct, layer, blocks, bearer=bearer)
        print(f"ghcr-full result={result}")
    print("mirror route failed the trial")
    return 1


if __name__ == "__main__":
    if sys.argv[1] == "generate":
        generate()
    else:
        sys.exit(run(sys.argv[1]))
