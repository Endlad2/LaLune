#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Try the individually uploaded Drive parts, then independent full-archive mirrors.
# Nothing reaches the build cache until it matches the script's pinned SDK digest.
set -euo pipefail

official=${1:?OpenWrt URL required}
destination=${2:?cache filename required}
expected=${3:?pinned SHA-256 required}
bytes=${4:?archive size required}
drive_ids=${5:-}
path=${official#https://downloads.openwrt.org/}
[[ "$official" == https://downloads.openwrt.org/releases/* &&
   "$expected" =~ ^[0-9a-f]{64}$ && "$bytes" =~ ^[1-9][0-9]*$ ]]

verified() {
    [[ -f "$1" && "$(stat -c %s -- "$1")" == "$bytes" ]] &&
        printf '%s  %s\n' "$expected" "$1" | sha256sum --check --status
}

if verified "$destination"; then
    printf '%s\n' "[openwrt-sdk] Using verified cached archive"
    exit 0
fi

work=$(mktemp -d -- "$(dirname -- "$destination")/sdk-download.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
archive="$work/archive"

download() {
    local url=$1 output=$2 max_bytes=$3
    curl -fsSL --http1.1 --proto '=https' --proto-redir '=https' \
        --retry 1 --retry-delay 2 --retry-all-errors --connect-timeout 15 \
        --max-time 150 --speed-limit 32768 --speed-time 35 \
        --max-filesize "$max_bytes" --output "$output" "$url"
}

drive_download() {
    local -a ids=()
    local i remaining part_size
    local size_per_part=$((84 * 1024 * 1024))
    read -r -a ids <<< "$drive_ids"
    (( ${#ids[@]} == (bytes + size_per_part - 1) / size_per_part )) || return 1
    for i in "${!ids[@]}"; do
        [[ "${ids[i]}" =~ ^[A-Za-z0-9_-]{20,100}$ ]] || return 1
    done
    : > "$archive"
    for i in "${!ids[@]}"; do
        printf '[openwrt-sdk] Google Drive part %d/%d\n' "$((i + 1))" "${#ids[@]}"
        remaining=$((bytes - i * size_per_part))
        part_size=$((remaining < size_per_part ? remaining : size_per_part))
        download "https://drive.usercontent.google.com/download?id=${ids[i]}&export=download&confirm=t" \
            "$work/part" "$part_size" || return 1
        [[ "$(stat -c %s -- "$work/part")" == "$part_size" ]] || return 1
        cat -- "$work/part" >> "$archive" || return 1
    done
    verified "$archive"
}

if [[ -n "$drive_ids" ]]; then
    if drive_download; then
        mv -f -- "$archive" "$destination"
        printf '%s\n' "[openwrt-sdk] Verified archive from Google Drive"
        exit 0
    fi
    printf '%s\n' "[openwrt-sdk] Drive unavailable or checksum mismatch; trying full-archive mirrors" >&2
fi

for base in https://openbsd.c3sl.ufpr.br/openwrt https://downloads.openwrt.org; do
    printf '[openwrt-sdk] Downloading from %s\n' "$base"
    if download "$base/$path" "$archive" "$bytes" && verified "$archive"; then
        mv -f -- "$archive" "$destination"
        exit 0
    fi
done

printf '%s\n' "[openwrt-sdk] All SDK sources failed verification or download" >&2
exit 1
