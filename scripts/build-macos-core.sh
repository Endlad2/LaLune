#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

name=$1
package_dir=$2
binary=$3
marker=$4
version=$5
source_dir="$PWD/core-source"
output="$PWD/core-output"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$output"
if [ "$name" = rovs-core ] || [ "$name" = csqttr-core ]; then
    # These pinned clients use Linux abstract sockets to receive Android TUN FDs.
    # macOS uses the packet socket bridge and must compile the unsupported stub.
    git -C "$source_dir" apply "$PWD/scripts/macos-packet-core-fd.patch"
fi
cd "$source_dir/$package_dir"

architectures=(aarch64 x86_64)
if [ "$name" = tots-client ]; then
    # The existing desktop backend exposes ToTS on Apple Silicon only.
    architectures=(aarch64)
fi

slices=()
for arch in "${architectures[@]}"; do
    target="$arch-apple-darwin"
    cargo build --locked --release --target "$target" --target-dir "$work/target" --bin "$binary"
    slices+=("$work/target/$target/release/$binary")
done
lipo -create "${slices[@]}" -output "$output/$name"
chmod 755 "$output/$name"
codesign --force --sign - "$output/$name"
printf '%s\n' "$version" > "$output/$marker"

if [ "$name" = tots-client ]; then
    tar -czf "$output/tots-client-aarch64-apple-darwin.tar.gz" \
        -C "$output" tots-client LATEST.ToTS \
        -C "$source_dir" LICENSE NOTICE Providers/jazz-session/LICENSE
fi
