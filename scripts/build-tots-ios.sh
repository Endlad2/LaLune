#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Compile with the same immutable ToTS revision used by LaLune's Android CI.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source_tree=${1:?pass the clean, pinned ToTS checkout}
output=${2:-"$root/Frontend/ios/ToTS/LaLuneToTS.xcframework"}
revision_file="$root/Core/ToTS-iOS/REVISION"
if [[ -s "$revision_file" ]]; then
    default_commit=$(<"$revision_file")
else
    default_commit=$(python3 -c 'import json; print(json.load(open("'"$root"'/Core/ToTS/release.json"))["commit"])')
fi
expected=${LALUNE_TOTS_COMMIT:-$default_commit}
test "$(git -C "$source_tree" rev-parse HEAD)" = "$expected"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/src"
git -C "$source_tree" archive "$expected" | tar -xf - -C "$work/src"
src="$work/src"
install -m 644 "$root/Core/ToTS-iOS/bridge.rs" "$src/tots-ios/src/lalune.rs"
install -m 644 "$root/Core/ToTS-iOS/turn.rs" "$src/tots-ios/src/turn.rs"
install -m 644 "$root/Core/ToTS-iOS/oneme_ca.pem" "$src/tots-ios/src/oneme_ca.pem"
for module in workers bootstrap; do
    install -m 644 "$src/tots-client/src/$module.rs" "$src/tots-ios/src/$module.rs"
done
printf '\nmod bootstrap;\nmod workers;\nmod lalune;\n' >> "$src/tots-ios/src/lib.rs"
cat >> "$src/tots-ios/Cargo.toml" <<'EOF'
anyhow.workspace = true
base64.workspace = true
futures-util.workspace = true
portable-atomic.workspace = true
reqwest.workspace = true
tokio.workspace = true
tokio-tungstenite.workspace = true
tracing.workspace = true
tracing-subscriber.workspace = true
uuid.workspace = true
rmpv = "1"
zstd = "0.13"
lz4_flex = "0.11"
sha2.workspace = true
rustls = { version = "0.23", default-features = false, features = ["ring", "std", "logging", "tls12"] }
tokio-rustls = { version = "0.26", default-features = false, features = ["ring", "logging", "tls12"] }

[dev-dependencies]
tokio = { workspace = true, features = ["test-util"] }
EOF
# The iOS bridge adds its own direct dependencies (MAX TURN decoding and the
# HTTP/websocket clients). Let Cargo extend the pinned lock with just those
# edges instead of editing the lock by hand.
cargo metadata --format-version 1 --manifest-path "$src/Cargo.toml" >/dev/null

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-"$work/target"}"
if [[ "${LALUNE_TOTS_HOST_TESTS:-0}" == 1 ]]; then
    cargo test --locked --manifest-path "$src/Cargo.toml" --package tots-ios --lib lalune::tests
    exit 0
fi
export IPHONEOS_DEPLOYMENT_TARGET=16.7
# webrtc-util's locked nix 0.26 enables the macOS kernel-control structs on
# iOS too. Modern libc exposes those structs on macOS only. Patch the
# downloaded, lockfile-verified copy in this scratch build.
cargo fetch --locked --target aarch64-apple-ios --manifest-path "$src/Cargo.toml"
manifest=$(cargo metadata --offline --locked --format-version 1 \
    --filter-platform aarch64-apple-ios --manifest-path "$src/Cargo.toml" | \
    python3 -c 'import json, sys; print(next(p["manifest_path"] for p in json.load(sys.stdin)["packages"] if p["name"] == "nix" and p["version"] == "0.26.4"))')
cp -R "$(dirname "$manifest")" "$src/nix-ios"
chmod u+w "$src/nix-ios/src/lib.rs" "$src/nix-ios/src/sys/socket/"{addr,mod}.rs
python3 - "$src" <<'PYTHON'
from pathlib import Path
import re
import sys
src = Path(sys.argv[1])
old = 'any(target_os = "ios", target_os = "macos")'
lib = src / 'nix-ios/src/lib.rs'
text = lib.read_text()
# Cargo caps lints for registry sources; use the same treatment for
# platform-gated dead code in this local checkout of the dependency.
lib.write_text(text.replace('#![deny(unused)]',
                            '#![deny(unused)]\n#![cfg_attr(target_os = "ios", allow(dead_code))]'))
socket = src / 'nix-ios/src/sys/socket'
module = socket / 'mod.rs'
text = module.read_text()
assert text.count(old) == 3
module.write_text(text.replace(old, 'target_os = "macos"'))
addr = socket / 'addr.rs'
text = addr.read_text()
assert text.count(old) == 18
# AddressFamily::System itself still exists on iOS. Only the typed
# sockaddr_ctl integration must be limited to macOS.
text = text.replace(old, 'target_os = "macos"')
text = text.replace('/// KEXT Controls and Notifications\n    #[cfg(target_os = "macos")]',
                    '/// KEXT Controls and Notifications\n    #[cfg(' + old + ')]')
addr.write_text(text)
manifest = src / 'Cargo.toml'
with manifest.open('a') as f:
    f.write('\n[patch.crates-io]\nnix = { path = "nix-ios" }\n')
lock = src / 'Cargo.lock'
text, count = re.subn(r'(name = "nix"\nversion = "0\.26\.4"\n)source = "[^"]+"\nchecksum = "[^"]+"\n',
                      r'\1', lock.read_text())
assert count == 1
lock.write_text(text)
PYTHON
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
