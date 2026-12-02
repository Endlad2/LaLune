#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Download the macOS release assets before signing and packaging the app.
set -euo pipefail
DEST="$1"
mkdir -p "$DEST"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

download() {
  local repo="$1" tag="$2" asset="$3" output="$4"
  curl -fL --retry 3 --connect-timeout 30 --max-time 600 \
    -o "$output" "https://github.com/Endlad2/$repo/releases/download/$tag/$asset"
  test -s "$output"
}
latest_tag() {
  gh release view --repo "Endlad2/$1" --json tagName --jq .tagName
}

# Use one tag for each binary and its metadata (avoid a latest/LATEST race).
CSQTT="$(latest_tag csqtt-core)"
CSQTTR="$(latest_tag csqttr-core)"
CSQTT_219="2026.09.17.17.36"
TOTS="$(latest_tag ToTS)"
WDTT="$(latest_tag wdtt-rslib)"
for tag in "$CSQTT" "$CSQTTR" "$TOTS" "$WDTT"; do test -n "$tag"; done

download csqtt-core "$CSQTT" client-macos-x86_64 "$DEST/csqtt-core"
download csqtt-core "$CSQTT_219" client-macos-x86_64 "$DEST/csqtt-219"
download csqttr-core "$CSQTTR" client-macos-x86_64 "$DEST/csqttr-core"
download wdtt-rslib "$WDTT" wdtt-core-macos-universal "$DEST/wdtt-core"
download ToTS "$TOTS" tots-client-aarch64-apple-darwin.tar.gz "$TMP/tots.tar.gz"
mkdir -p "$TMP/tots"
tar -xzf "$TMP/tots.tar.gz" -C "$TMP/tots"
TOTS_BIN="$(find "$TMP/tots" -type f -name tots-client -print -quit)"
test -n "$TOTS_BIN"
cp "$TOTS_BIN" "$DEST/tots-client"

printf '%s\n' "$CSQTT" > "$DEST/LATEST.Csqtt"
printf '%s\n' "$CSQTT_219" > "$DEST/LATEST.CSQTT-2.1.9"
printf '%s\n' "$CSQTTR" > "$DEST/LATEST.Csqttr"
# The desktop API uses the literal "latest" for these two protocols.
printf '%s\n' latest > "$DEST/LATEST.ToTS"
printf '%s\n' latest > "$DEST/LATEST.WDTToR"

for core in csqtt-core csqtt-219 csqttr-core; do
  lipo -verify_arch x86_64 "$DEST/$core"
done
lipo -verify_arch arm64 x86_64 "$DEST/wdtt-core"
lipo -verify_arch arm64 "$DEST/tots-client"

for core in csqtt-core csqtt-219 csqttr-core wdtt-core tots-client; do
  chmod 755 "$DEST/$core"
  codesign --force --sign - "$DEST/$core"
  codesign --verify --strict "$DEST/$core"
done
