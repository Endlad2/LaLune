#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
sources=${1:?pass the directory with the pinned iOS core checkouts}
prebuilt=${2:-"$root/ios-prebuilt"}
output="$root/Frontend/ios/Core"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$output"
export IPHONEOS_DEPLOYMENT_TARGET=16.7
export SDKROOT
SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path)
target=aarch64-apple-ios

build() {
    local source=$1 library=$2 destination=$3
    shift 3
    # These pinned source snapshots use upstream's unlocked iOS build.
    # Some checked-in locks predate the iOS manifest at the same revision.
    printf 'Building %s for %s\n' "$destination" "$target"
    cargo build --release --lib --target "$target" \
        --manifest-path "$source/Cargo.toml" --target-dir "$work/target" "$@"
    local archive="$work/target/$target/release/lib$library.a"
    lipo "$archive" -verify_arch arm64
    install -m 644 "$archive" "$output/lib$destination.a"
}

# LuaJIT first builds minilua/buildvm for the runner, then builds the
# library for iOS. The host compiler needs its own SDK.
host_sdk=$(xcrun --sdk macosx --show-sdk-path)
host_target="$(uname -m)-apple-macos12.0"
host_cc="/usr/bin/env -u IPHONEOS_DEPLOYMENT_TARGET -u SDKROOT /usr/bin/clang -target $host_target -isysroot '$host_sdk'"
TARGET_SYS=iOS HOST_CC="$host_cc" \
    build "$sources/jorey" jorey jorey --no-default-features --features ios-ffi

copy="$work/csqtt219"
mkdir -p "$copy"
cp -R "$sources/csqtt219/." "$copy/"
# The legacy ABI has a different signature and must not shadow the current
# CSQTT entry points when both archives are linked into the extension.
python3 - "$copy/ios-core/lib.rs" <<'PY'
from pathlib import Path
import re
import sys
path = Path(sys.argv[1])
source = path.read_text()
symbols = re.findall(r'extern "C" fn (csqtt_\w+)\(', source)
assert {"csqtt_run", "csqtt_stop", "csqtt_set_log_callback"} <= set(symbols)
for symbol in symbols:
    source = re.sub(rf"\b{symbol}\b", symbol.replace("csqtt_", "csqtt219_", 1), source)
source = re.sub(r'#\[path = "\.\./([^/"]+\.rs)"\]', r'#[path = "../rust-client/\1"]', source)
path.write_text(source.replace('../../shared/', '../shared/'))
shared = path.with_name("shared.rs")
shared.write_text(shared.read_text().replace('../../shared/', '../shared/'))
for rust in (path, shared):
    for relative in re.findall(r'#\[path = "([^"]+)"\]', rust.read_text()):
        assert (rust.parent / relative).is_file(), f"{rust}: missing {relative}"
PY
# In this revision primp was moved under rust-client, but the iOS
# manifest still points to the former location.
python3 - "$copy/ios-core/Cargo.toml" <<'PYTHON'
from pathlib import Path
import sys
path = Path(sys.argv[1])
source = path.read_text()
old = 'primp = { path = "../vendor/primp" }'
assert source.count(old) == 1
path.write_text(source.replace(old, 'primp = { path = "../rust-client/vendor/primp" }'))
PYTHON
build "$copy/ios-core" csqtt_ios_core csqtt219_ios_core

# Current CSQTT / CSQTTR / RoVS iOS libraries are produced by their own CI and
# pinned in Core/*/release.json. Only the legacy CSQTT 2.1.9 core and Jorey are
# still built here because they need LaLune-specific symbol/feature wiring.
for pair in \
    "csqtt_ios_core:libcsqtt_ios_core.a" \
    "csqttr_ios_core:libcsqttr_ios_core.a" \
    "rovs_ios_core:librovs_ios_core.a"; do
    destination=${pair%%:*}
    source=${pair#*:}
    test -s "$prebuilt/$source" || {
        echo "missing prebuilt iOS core: $prebuilt/$source" >&2
        exit 1
    }
    install -m 644 "$prebuilt/$source" "$output/lib$destination.a"
done
