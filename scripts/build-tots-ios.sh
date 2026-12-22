#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Compile with the same immutable ToTS revision used by LaLune's Android CI.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source_tree=${1:?pass the clean, pinned ToTS checkout}
output=${2:-"$root/Frontend/ios/ToTS/LaLuneToTS.xcframework"}
expected=f818d3052312e6fb84917fd14c302697b611934e
test "$(git -C "$source_tree" rev-parse HEAD)" = "$expected"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/src"
git -C "$source_tree" archive "$expected" | tar -xf - -C "$work/src"
src="$work/src"
install -m 644 "$root/Core/ToTS-iOS/bridge.rs" "$src/tots-ios/src/lalune.rs"
for module in workers bootstrap; do
    install -m 644 "$src/tots-client/src/$module.rs" "$src/tots-ios/src/$module.rs"
done
printf '\nmod bootstrap;\nmod workers;\nmod lalune;\n' >> "$src/tots-ios/src/lib.rs"
printf '\nanyhow.workspace = true\nportable-atomic.workspace = true\ntokio.workspace = true\ntracing.workspace = true\n\n[dev-dependencies]\ntokio = { workspace = true, features = ["test-util"] }\nuuid.workspace = true\n' >> "$src/tots-ios/Cargo.toml"
# Record the additional direct edge to already locked Tokio.
python3 - "$src/Cargo.lock" <<'PY'
from pathlib import Path
import sys
lock = Path(sys.argv[1])
raw = lock.read_text()
old = '''name = "tots-ios"
version = "0.2.0"
dependencies = [
 "libc",
 "serde_json",
 "tots-core",
]'''
assert raw.count(old) == 1, "unexpected pinned ToTS lock entry"
lock.write_text(raw.replace(old, old.replace(' "libc",', ' "anyhow",\n "libc",\n "portable-atomic",').replace(' "tots-core",', ' "tokio",\n "tots-core",\n "tracing",\n "uuid",')))
PY

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-"$work/target"}"
if [[ "${LALUNE_TOTS_HOST_TESTS:-0}" == 1 ]]; then
    cargo test --locked --manifest-path "$src/Cargo.toml" --package tots-ios --lib lalune::tests
    exit 0
fi
export IPHONEOS_DEPLOYMENT_TARGET=16.7
rustup target add aarch64-apple-ios
SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path) \
    cargo rustc --locked --release --target aarch64-apple-ios --manifest-path "$src/Cargo.toml" \
    --package tots-ios --lib --crate-type staticlib
test -s "$CARGO_TARGET_DIR/aarch64-apple-ios/release/libtots_ios.a"
mkdir -p "$(dirname -- "$output")"
xcodebuild -create-xcframework \
    -library "$CARGO_TARGET_DIR/aarch64-apple-ios/release/libtots_ios.a" \
    -headers "$root/Core/ToTS-iOS/include" \
    -output "$work/LaLuneToTS.xcframework"
# Replace only the named generated output; never overwrite another directory.
if [[ -e "$output" && ! -f "$output/Info.plist" ]]; then
    printf 'Refusing to overwrite %s\n' "$output" >&2
    exit 1
fi
if [[ -e "$output" ]]; then mv "$output" "$work/previous.xcframework"; fi
mv "$work/LaLuneToTS.xcframework" "$output"
test -s "$output/Info.plist"
