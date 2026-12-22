#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
output=${1:-"$root/Frontend/ios/Soar/LaluneSoar.xcframework"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export IPHONEOS_DEPLOYMENT_TARGET=16.7
export CARGO_TARGET_DIR="$root/Core/Soar/target"
for spec in aarch64-apple-ios:iphoneos aarch64-apple-ios-sim:iphonesimulator x86_64-apple-ios:iphonesimulator; do
    target=${spec%:*}
    sdk=${spec#*:}
    rustup target add "$target"
    SDKROOT=$(xcrun --sdk "$sdk" --show-sdk-path) \
        cargo rustc --locked --release --target "$target" --manifest-path "$root/Core/Soar/Cargo.toml" \
        --lib --crate-type staticlib
    test -s "$CARGO_TARGET_DIR/$target/release/liblalune_soar.a"
done
lipo -create -output "$work/liblalune_soar.a" \
    "$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/liblalune_soar.a" \
    "$CARGO_TARGET_DIR/x86_64-apple-ios/release/liblalune_soar.a"
for arch in arm64 x86_64; do lipo "$work/liblalune_soar.a" -verify_arch "$arch"; done
mkdir -p "$(dirname -- "$output")"
xcodebuild -create-xcframework \
    -library "$CARGO_TARGET_DIR/aarch64-apple-ios/release/liblalune_soar.a" \
    -library "$work/liblalune_soar.a" \
    -output "$work/LaluneSoar.xcframework"
# Replace only the named generated output; never remove a manually supplied directory.
if [[ -e "$output" && ! -f "$output/Info.plist" ]]; then
    printf 'Refusing to overwrite %s\n' "$output" >&2
    exit 1
fi
if [[ -e "$output" ]]; then mv "$output" "$work/previous.xcframework"; fi
mv "$work/LaluneSoar.xcframework" "$output"
test -s "$output/Info.plist"
