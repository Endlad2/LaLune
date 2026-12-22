#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Assemble and verify cores built by the macOS matrix.
set -euo pipefail

source_dir=$1
destination=$2
mkdir -p "$destination"

for core in csqtt-core csqtt-219 csqttr-core rovs-core tots-client lalune-soar; do
    test -s "$source_dir/$core"
    install -m 755 "$source_dir/$core" "$destination/$core"
    archs=(arm64 x86_64)
    if [ "$core" = tots-client ]; then archs=(arm64); fi
    for arch in "${archs[@]}"; do lipo "$destination/$core" -verify_arch "$arch"; done
    codesign --verify --strict "$destination/$core"
done
for marker in LATEST.Csqtt LATEST.CSQTT-2.1.9 LATEST.Csqttr LATEST.RoVS LATEST.ToTS LATEST.Soar; do
    test -s "$source_dir/$marker"
    install -m 644 "$source_dir/$marker" "$destination/$marker"
done
