#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
app_pid=$1
target=$2
payload=$3
executable=$4
work=$5
mode=$6
backend=$7
manager=$8
manager_backup="$manager.$app_pid.previous"
manager_staged="$manager.$app_pid.pending"
manager_installed=false

staging=$payload
if [[ "$mode" = macos ]]; then staging=$(dirname "$payload"); fi
backup="$staging.previous"
merged="$staging.ready"

relaunch() {
    if [[ "$mode" = macos ]]; then
        /usr/bin/open "$target"
    else
        cd "$(dirname "$executable")"
        exec "$executable"
    fi
}

on_error() {
    local status=$?
    if [[ "$manager_installed" = true ]]; then mv "$manager" "$manager_staged"; fi
    if [[ -e "$manager_backup" ]]; then mv "$manager_backup" "$manager"; fi
    if [[ -e "$backup" ]]; then
        if [[ -e "$target" ]]; then mv "$target" "$staging.failed"; fi
        mv "$backup" "$target"
    fi
    if [[ "$mode" = macos ]]; then
        /usr/bin/osascript -e 'display alert "LaLune" message "Не удалось установить обновление."' || true
    elif command -v zenity >/dev/null; then
        zenity --error --title LaLune --text 'Не удалось установить обновление.' || true
    fi
    if ! kill -0 "$app_pid" 2>/dev/null; then relaunch || true; fi
    exit "$status"
}

exec >> "$work/update.log" 2>&1
trap on_error ERR
for (( attempt=0; attempt<300; attempt++ )); do
    kill -0 "$app_pid" 2>/dev/null || break
    sleep 0.1
done
if kill -0 "$app_pid" 2>/dev/null; then false; fi
if [[ "$mode" = package ]]; then exec /usr/bin/lalune; fi

if [[ "$mode" = portable ]]; then
    mkdir "$merged"
    cp -a "$target/." "$merged/"
    cp -a --remove-destination "$payload/." "$merged/"
    payload=$merged
    install -d "$(dirname "$manager")"
    install -m 755 "$backend" "$manager_staged"
fi

mv "$target" "$backup"
mv "$payload" "$target"
if [[ "$mode" = portable ]]; then
    if [[ -e "$manager" ]]; then mv "$manager" "$manager_backup"; fi
    mv "$manager_staged" "$manager"
    manager_installed=true
fi
relaunch
