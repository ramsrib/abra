#!/usr/bin/env bash
# Build the pinned tinyasr static library (`shells/mac/Vendor/libtinyasr.a`) with
# Abra's direct push-to-talk C entry point (`tinyasr_ptt_decode`).
#
# Uses a sparse git clone (~400 KB instead of the full 2 GB model repo) and
# caches the result in `shells/mac/Vendor/libtinyasr.a` keyed by commit + patch SHA.
# Set `TINYASR_BUILD_HOST=<ssh-host>` to offload Rust compilation to a remote Mac.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TINYASR_REPO="https://github.com/dkaraush/tinyasr.git"
TINYASR_REV="388ffb2eb7d3ba39d9c6b39272f2d6a47b1dc454"

EXT_SRC="$ROOT/scripts/tinyasr_ptt_ext.rs"
VENDOR_DIR="$ROOT/shells/mac/Vendor"
OUT_LIB="$VENDOR_DIR/libtinyasr.a"
STAMP_FILE="$VENDOR_DIR/.tinyasr.stamp"

EXT_SHA="$(shasum -a 256 "$EXT_SRC" | awk '{print $1}')"
ARCH="$(uname -m)"
WANT_STAMP="${TINYASR_REV}:${EXT_SHA}:${ARCH}"

if [[ "${FORCE:-0}" != "1" && -f "$OUT_LIB" && -f "$STAMP_FILE" ]]; then
    if [[ "$(cat "$STAMP_FILE")" == "$WANT_STAMP" ]]; then
        echo "tinyasr: up to date ($OUT_LIB)"
        exit 0
    fi
fi

mkdir -p "$VENDOR_DIR"

if [[ -n "${TINYASR_BUILD_HOST:-}" ]]; then
    echo "tinyasr: building on $TINYASR_BUILD_HOST ($TINYASR_REV)..."
    REMOTE_DIR="/tmp/abra-tinyasr-build"
    ssh "$TINYASR_BUILD_HOST" "mkdir -p '$REMOTE_DIR'"
    scp -q "$EXT_SRC" "$TINYASR_BUILD_HOST:$REMOTE_DIR/tinyasr_ptt_ext.rs"
    ssh "$TINYASR_BUILD_HOST" bash -s -- "$TINYASR_REPO" "$TINYASR_REV" "$REMOTE_DIR" <<'REMOTE_EOF'
set -euo pipefail
REPO="$1"
REV="$2"
WORK="$3"
SRC="$WORK/src"

if [[ ! -d "$SRC/.git" ]]; then
    rm -rf "$SRC"
    git clone --no-checkout --filter=blob:none --sparse "$REPO" "$SRC"
    git -C "$SRC" sparse-checkout set --no-cone /Cargo.toml /src/ /include/
fi
git -C "$SRC" fetch --depth 1 origin "$REV" >/dev/null 2>&1 || true
git -C "$SRC" checkout --force "$REV"
git -C "$SRC" checkout -- src/ffi.rs

if ! grep -q "tinyasr_ptt_decode" "$SRC/src/ffi.rs"; then
    cat "$WORK/tinyasr_ptt_ext.rs" >> "$SRC/src/ffi.rs"
fi

cd "$SRC"
cargo build --release --features c-api
REMOTE_EOF
    scp -q "$TINYASR_BUILD_HOST:$REMOTE_DIR/src/target/release/libtinyasr.a" "$OUT_LIB.tmp"
    mv "$OUT_LIB.tmp" "$OUT_LIB"
    printf '%s\n' "$WANT_STAMP" > "$STAMP_FILE"
    echo "tinyasr: built ✔ -> $OUT_LIB"
    exit 0
fi

if ! command -v cargo >/dev/null 2>&1; then
    echo "tinyasr: cargo not found; install Rust or set TINYASR_BUILD_HOST=<host>" >&2
    exit 1
fi

SRC="$ROOT/.build/tinyasr-src"
if [[ ! -d "$SRC/.git" ]]; then
    rm -rf "$SRC"
    mkdir -p "$(dirname "$SRC")"
    git clone --no-checkout --filter=blob:none --sparse "$TINYASR_REPO" "$SRC"
    git -C "$SRC" sparse-checkout set --no-cone /Cargo.toml /src/ /include/
fi
git -C "$SRC" fetch --depth 1 origin "$TINYASR_REV" >/dev/null 2>&1 || true
git -C "$SRC" checkout --force "$TINYASR_REV"
git -C "$SRC" checkout -- src/ffi.rs

if ! grep -q "tinyasr_ptt_decode" "$SRC/src/ffi.rs"; then
    cat "$EXT_SRC" >> "$SRC/src/ffi.rs"
fi

echo "tinyasr: compiling release staticlib ($TINYASR_REV)..."
(cd "$SRC" && cargo build --release --features c-api)
cp "$SRC/target/release/libtinyasr.a" "$OUT_LIB.tmp"
mv "$OUT_LIB.tmp" "$OUT_LIB"
printf '%s\n' "$WANT_STAMP" > "$STAMP_FILE"
echo "tinyasr: built ✔ -> $OUT_LIB"
