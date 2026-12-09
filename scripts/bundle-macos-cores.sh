#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Bundle the macOS release assets and the ToTS binary built by build-apple.yml.
set -euo pipefail
DEST="$1"
TOTS_BIN="$2"
TOTS_REVISION="$3"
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
WDTT="$(latest_tag wdtt-rslib)"
for tag in "$CSQTT" "$CSQTTR" "$WDTT"; do test -n "$tag"; done

download csqtt-core "$CSQTT" client-macos-x86_64 "$DEST/csqtt-core"
download csqtt-core "$CSQTT_219" client-macos-x86_64 "$DEST/csqtt-219"
download csqttr-core "$CSQTTR" client-macos-x86_64 "$DEST/csqttr-core"
python3 "$(dirname "$0")/fetch-rovs-asset.py" client-macos-x86_64 "$DEST/rovs-core"
printf '%s\n' '2026.12.09.06.50' > "$DEST/LATEST.RoVS"
download wdtt-rslib "$WDTT" wdtt-core-macos-universal "$DEST/wdtt-core"
test -s "$TOTS_BIN"
cp "$TOTS_BIN" "$DEST/tots-client"

printf '%s\n' "$CSQTT" > "$DEST/LATEST.Csqtt"
printf '%s\n' "$CSQTT_219" > "$DEST/LATEST.CSQTT-2.1.9"
printf '%s\n' "$CSQTTR" > "$DEST/LATEST.Csqttr"
# The ToTS revision identifies the bundled binary even when there is no upstream macOS asset.
printf '%s\n' "$TOTS_REVISION" > "$DEST/LATEST.ToTS"
printf '%s\n' latest > "$DEST/LATEST.WDTToR"

for core in csqtt-core csqtt-219 csqttr-core rovs-core; do
  lipo "$DEST/$core" -verify_arch x86_64
done
lipo "$DEST/wdtt-core" -verify_arch arm64 x86_64
lipo "$DEST/tots-client" -verify_arch arm64

for core in csqtt-core csqtt-219 csqttr-core rovs-core wdtt-core tots-client; do
  chmod 755 "$DEST/$core"
  codesign --force --sign - "$DEST/$core"
  codesign --verify --strict "$DEST/$core"
done
