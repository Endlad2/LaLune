#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# The DMG contains the macOS cores built by CI. The backend installs its own
# bundled cores on first launch, in the same data directory as the runtime API.
set -euo pipefail

URL_DMG="https://github.com/Endlad2/LaLune/releases/latest/download/LaLune-macOS.dmg"
APP_DEST="/Applications/LaLune.app"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lalune-macos.XXXXXX")"
MOUNT_POINT="$TMP_DIR/mounted-dmg"
MOUNTED=0

cleanup() {
  if [ "$MOUNTED" = 1 ]; then
    hdiutil detach "$MOUNT_POINT" -quiet >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
fail() { printf '[-] %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || fail "Этот установщик предназначен только для macOS."
mkdir -p "$MOUNT_POINT"
printf '[*] Скачиваю LaLune DMG со встроенными ядрами...\n'
curl -fL --retry 3 --connect-timeout 30 --max-time 900 \
  -o "$TMP_DIR/LaLune-macOS.dmg" "$URL_DMG"
hdiutil attach "$TMP_DIR/LaLune-macOS.dmg" -readonly -nobrowse -mountpoint "$MOUNT_POINT" >/dev/null
MOUNTED=1

APP_SOURCE="$MOUNT_POINT/LaLune.app"
if [ ! -d "$APP_SOURCE" ]; then APP_SOURCE="$MOUNT_POINT/lalune.app"; fi
[ -d "$APP_SOURCE" ] || fail "В DMG не найден .app bundle."
CORES="$APP_SOURCE/Contents/Resources/cores"
for core in csqtt-core csqtt-219 csqttr-core rovs-core tots-client lalune-soar; do
  [ -s "$CORES/$core" ] && [ -x "$CORES/$core" ] || fail "В DMG отсутствует ядро $core. Нужен новый релиз LaLune."
done
codesign --verify --deep --strict "$APP_SOURCE" || fail "Ошибка проверки подписи приложения."

arch="$(uname -m)"
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then arch=aarch64; fi
release_url="${URL_DMG%/*}"
for asset in "lalune-jorey-macos-$arch" LATEST.Jorey; do
  curl -fL --retry 3 --connect-timeout 30 --max-time 120 \
    -o "$TMP_DIR/$asset" "$release_url/$asset"
done
app_data="${LALUNE_APP_DIR:-$HOME/.la-lune}"
mkdir -p "$app_data"
install -m 755 "$TMP_DIR/lalune-jorey-macos-$arch" "$app_data/lalune-jorey"
install -m 644 "$TMP_DIR/LATEST.Jorey" "$app_data/LATEST.Jorey"

sudo -v
sudo rm -rf "$APP_DEST"
sudo ditto "$APP_SOURCE" "$APP_DEST"
printf '[+] LaLune установлен: %s\n' "$APP_DEST"
printf 'Ядра уже в приложении и будут доступны после первого запуска бэкенда.\n'
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != 1 ]; then
  printf 'ToTS пока не поддерживает Intel macOS.\n'
fi
