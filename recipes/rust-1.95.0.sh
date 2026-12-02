#!/usr/bin/env bash
# tool-object: name rust-1.95.0-minimal-rustfmt-clippy
# tool-object: version rust 1.95.0
# tool-object: version rustup-init 1.28.2
#
# Rust 1.95.0, the minimal profile (no docs) with rustfmt and clippy, wholly inside <dest>.
# Use it with RUSTUP_HOME=<dest>/rustup, a writable CARGO_HOME elsewhere (cargo downloads
# crates there, and a mounted object is read-only) and
# PATH=<dest>/rustup/toolchains/1.95.0-<triple>/bin.
set -euo pipefail
dest="${1:?usage: rust-1.95.0.sh <dest>}"
# rustup-init's SHA-256 is pinned here: a checksum fetched beside the file would prove
# nothing against the site that serves both. The toolchain rustup then downloads is checked
# by rustup against that site's own manifest.
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) triple=x86_64-unknown-linux-gnu
        want=20a06e644b0d9bd2fbdbfd52d42540bdde820ea7df86e92e533c073da0cdd43c ;;
    Linux-aarch64) triple=aarch64-unknown-linux-gnu
        want=e3853c5a252fca15252d07cb23a1bdd9377a8c6f3efa01531109281ae47f841c ;;
    Darwin-arm64) triple=aarch64-apple-darwin
        want=20ef5516c31b1ac2290084199ba77dbbcaa1406c45c1d978ca68558ef5964ef5 ;;
    *) echo "rust recipe: unsupported host $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
url="https://static.rust-lang.org/rustup/archive/1.28.2/$triple/rustup-init"
curl --proto '=https' --tlsv1.2 -fsSL --retry 5 -o "$work/rustup-init" "$url"
if command -v sha256sum >/dev/null 2>&1; then
    got="$(sha256sum "$work/rustup-init" | cut -d' ' -f1)"
else
    got="$(shasum -a 256 "$work/rustup-init" | cut -d' ' -f1)"
fi
[ "$want" = "$got" ] || { echo "rust recipe: rustup-init does not match its checksum" >&2; exit 1; }
chmod +x "$work/rustup-init"
RUSTUP_HOME="$dest/rustup" CARGO_HOME="$work/cargo" "$work/rustup-init" -y --no-modify-path \
    --profile minimal --component rustfmt,clippy --default-toolchain 1.95.0
rm -rf "${dest:?}/rustup/downloads" "${dest:?}/rustup/tmp"
