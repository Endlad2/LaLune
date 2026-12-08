#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# The DMG contains every published macOS core. The backend installs its own
# bundled cores on first launch, in the same data directory as the runtime API.
set -euo pipefail

URL_DMG="https://github.com/Endlad2/LaLune/releases/latest/download/LaLune-macOS.dmg"
# RoVS (Endlad2/RoVS) публикует ядро отдельным релизом: в старых DMG его нет,
# поэтому установщик докачивает его best-effort в каталог данных бэкенда.
REPO_ROVS="Endlad2/RoVS"
URL_ROVS_CORE="https://github.com/${REPO_ROVS}/releases/latest/download/client-macos-x86_64"
URL_ROVS_LATEST="https://raw.githubusercontent.com/${REPO_ROVS}/refs/heads/main/LATEST"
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
for core in csqtt-core csqtt-219 csqttr-core wdtt-core tots-client; do
  [ -s "$CORES/$core" ] && [ -x "$CORES/$core" ] || fail "В DMG отсутствует ядро $core. Нужен новый релиз LaLune."
done
codesign --verify --deep --strict "$APP_SOURCE" || fail "Ошибка проверки подписи приложения."

# RoVS: ядро берётся из DMG, если оно там есть; иначе качаем в ~/.la-lune,
# откуда его читает бэкенд. Любая ошибка здесь не должна ломать установку.
install_rovs_core() {
  local data_dir="${HOME}/.la-lune"
  if [ -s "$CORES/rovs-core" ]; then
    printf '[+] RoVS core уже в DMG\n'
    return 0
  fi
  mkdir -p "$data_dir" || return 0
  printf '[*] Докачиваю RoVS core...\n'
  if curl -fL --retry 2 --retry-delay 2 --connect-timeout 30 --max-time 600 \
      -o "$data_dir/rovs-core.part" "$URL_ROVS_CORE"; then
    mv -f "$data_dir/rovs-core.part" "$data_dir/rovs-core"
    chmod +x "$data_dir/rovs-core"
    if curl -fL --retry 2 --retry-delay 2 --connect-timeout 30 --max-time 60 \
        -o "$data_dir/LATEST.ROVS.part" "$URL_ROVS_LATEST"; then
      mv -f "$data_dir/LATEST.ROVS.part" "$data_dir/LATEST.ROVS"
    else
      rm -f "$data_dir/LATEST.ROVS.part"
    fi
    printf '[+] RoVS core установлен: %s\n' "$data_dir/rovs-core"
  else
    rm -f "$data_dir/rovs-core.part"
    printf '[!] RoVS core недоступен; установка продолжится без него.\n' >&2
  fi
  return 0
}

sudo -v
sudo rm -rf "$APP_DEST"
sudo ditto "$APP_SOURCE" "$APP_DEST"
install_rovs_core
printf '[+] LaLune установлен: %s\n' "$APP_DEST"
printf 'Ядра уже в приложении и будут доступны после первого запуска бэкенда.\n'
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ]; then
  printf 'Для x86_64-ядер CSQTT/CSQTTR на Apple Silicon необходима Rosetta 2.\n'
else
  printf 'ToTS пока не поддерживает Intel macOS.\n'
fi
