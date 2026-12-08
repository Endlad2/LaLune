#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# LaLune installer для Linux (CSQTT + CSQTTR + RoVS + ToTS + MRTT).
#
# Использование:
#   ./install.sh           — скачивает всё из интернета
#   ./install.sh --ci      — использует /tmp/.la-lune_downloader/

set -euo pipefail

REPO_LALUNE="Endlad2/LaLune"
REPO_CSQTT="Endlad2/csqtt-core"
REPO_CSQTTR="Endlad2/csqttr-core"
REPO_ROVS="Endlad2/RoVS"

URL_LALUNE_ZIP="https://github.com/${REPO_LALUNE}/releases/latest/download/LaLune-Linux.zip"
URL_BACKEND_ZIP="https://github.com/${REPO_LALUNE}/releases/latest/download/Backend-Linux.zip"
URL_LATEST_CSQTT="https://raw.githubusercontent.com/${REPO_CSQTT}/refs/heads/main/LATEST"
URL_CSQTTR_LATEST="https://raw.githubusercontent.com/${REPO_CSQTTR}/refs/heads/main/LATEST"
URL_ROVS_LATEST="https://raw.githubusercontent.com/${REPO_ROVS}/refs/heads/main/LATEST"
URL_ICON="https://raw.githubusercontent.com/${REPO_LALUNE}/refs/heads/main/icon.ico"
URL_TOTS_LINUX="https://github.com/${REPO_LALUNE}/releases/latest/download/tots-client-x86_64-unknown-linux-gnu.tar.gz"
REPO_MRTT="Endlad2/MRTT"
URL_MRTT_LINUX="https://github.com/${REPO_MRTT}/releases/latest/download/mrtt-client-linux-amd64"
URL_MDTT_LINUX="https://github.com/${REPO_MRTT}/releases/latest/download/mdtt-client-linux-amd64"
URL_MRTT_LATEST="https://github.com/${REPO_MRTT}/releases/latest/download/LATEST"

HOME_DIR="${HOME}"
APPDATA_DIR="${HOME_DIR}/.la-lune"
APP_DIR="${APPDATA_DIR}/app"
TEMP_DIR="/tmp/.la-lune_downloader"

APPLICATIONS_DIR="${HOME_DIR}/.local/share/applications"
DESKTOP_FILE="${APPLICATIONS_DIR}/lalune.desktop"
BIN_DIR="${HOME_DIR}/.local/bin"
BIN_LINK="${BIN_DIR}/lalune"
ICON_PATH="${APPDATA_DIR}/icon.ico"

CI_MODE=0
for arg in "$@"; do
    case "$arg" in
        --ci|-ci) CI_MODE=1 ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) ;;
    esac
done

c_cyan='\033[0;36m'; c_green='\033[0;32m'; c_yellow='\033[1;33m'
c_red='\033[0;31m'; c_gray='\033[0;90m'; c_reset='\033[0m'

step() { printf "${c_cyan}[*] %s${c_reset}\n" "$*"; }
ok()   { printf "${c_green}[+] %s${c_reset}\n" "$*"; }
warn() { printf "${c_yellow}[!] %s${c_reset}\n" "$*"; }
fail() { printf "${c_red}[-] %s${c_reset}\n" "$*" >&2; }
gray() { printf "${c_gray}    %s${c_reset}\n" "$*"; }

detect_csqtt_asset() {
    local arch; arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64) echo "client-linux-x86_64" ;;
        i386|i486|i586|i686) echo "client-linux-i686" ;;
        aarch64|arm64) echo "client-linux-arm64" ;;
        armv7l|armv7) echo "client-linux-armv7" ;;
        *) fail "Неподдерживаемая архитектура: $arch"; exit 1 ;;
    esac
}

download() {
    local url="$1" dest="$2"
    mkdir -p "$(dirname "$dest")"
    if [ -f "$dest" ]; then gray "уже есть: $(basename "$dest")"; return 0; fi
    gray "скачиваю: $url"
    local tmp="${dest}.part"
    if command -v curl >/dev/null 2>&1; then
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 30 --max-time 300 -o "$tmp" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$tmp" "$url"
    else
        fail "Нужен curl или wget"; exit 1
    fi
    mv -f "$tmp" "$dest"
}

unzip_overwrite() {
    local zip="$1" dest="$2"
    if ! command -v unzip >/dev/null 2>&1; then
        fail "Нужен unzip."; exit 1
    fi
    mkdir -p "$dest"
    unzip -oq "$zip" -d "$dest"
}

install_desktop_entry() {
    local exec_path="$1" icon_path="$2"
    mkdir -p "$APPLICATIONS_DIR" "$BIN_DIR"
    cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=LaLune
Comment=LaLune VPN Client
Exec=${exec_path}
Icon=${icon_path}
Terminal=false
Categories=Network;VPN;
StartupNotify=true
StartupWMClass=lalune
EOF
    chmod +x "$DESKTOP_FILE"
    ln -sf "$exec_path" "$BIN_LINK"
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database "$APPLICATIONS_DIR" 2>/dev/null || true
    fi
}

main() {
    echo
    printf "${c_green}========================================${c_reset}\n"
    printf "${c_green}     LaLune Installer (Linux)          ${c_reset}\n"
    printf "${c_green}     CSQTT + CSQTTR + RoVS + ToTS ${c_reset}\n"
    printf "${c_green}========================================${c_reset}\n"
    echo

    local csqtt_asset
    csqtt_asset="$(detect_csqtt_asset)"
    gray "CSQTT:    $csqtt_asset"

    mkdir -p "$TEMP_DIR"

    step "Получаю файлы..."
    local lalune_zip="${TEMP_DIR}/LaLune-Linux.zip"
    local backend_zip="${TEMP_DIR}/Backend-Linux.zip"
    local csqtt_exe="${TEMP_DIR}/${csqtt_asset}"
    local csqtt219_asset="${csqtt_asset}"
    local csqtt219_exe="${TEMP_DIR}/csqtt-219"
    local latest_csqtt219="${TEMP_DIR}/LATEST.CSQTT-2.1.9"
    local csqttr_asset="${csqtt_asset}"
    local csqttr_exe="${TEMP_DIR}/${csqttr_asset}"
    local latest_csqttr="${TEMP_DIR}/LATEST.CSQTTR"
    # RoVS публикует те же имена ассетов, что и csqtt-core.
    local rovs_asset="${csqtt_asset}"
    local rovs_exe="${TEMP_DIR}/rovs-core"
    local latest_rovs="${TEMP_DIR}/LATEST.ROVS"
    local latest_csqtt="${TEMP_DIR}/LATEST.Csqtt"
    local icon_file="${TEMP_DIR}/icon.ico"
    local tots_archive="${TEMP_DIR}/tots-client-x86_64-unknown-linux-gnu.tar.gz"
    local tots_supported=0
    case "$(uname -m)" in x86_64|amd64) tots_supported=1 ;; esac
    local mrtt_exe="${TEMP_DIR}/mrtt-client-linux-amd64"
    local mdtt_exe="${TEMP_DIR}/mdtt-client-linux-amd64"
    local mrtt_latest="${TEMP_DIR}/LATEST.MRTT"
    local mrtt_supported="$tots_supported"

    if [ "$CI_MODE" = "1" ]; then
        [ -f "$latest_csqtt219" ] || printf '%s' '2026.09.17.17.36' > "$latest_csqtt219"
        local missing=()
        for f in "$lalune_zip" "$backend_zip" "$csqtt_exe" "$csqtt219_exe" "$csqttr_exe" \
                 "$latest_csqtt" "$latest_csqtt219" "$latest_csqttr" "$icon_file"; do
            [ -f "$f" ] || missing+=("$f")
        done
        if [ "$tots_supported" = "1" ] && [ ! -f "$tots_archive" ]; then
            step "ToTS archive отсутствует в CI staging — скачиваю latest release"
            download "$URL_TOTS_LINUX" "$tots_archive"
        fi
        if [ "$mrtt_supported" = "1" ] && [ ! -f "$mrtt_exe" ]; then
            step "MRTT core отсутствует в CI staging — скачиваю latest release"
            download "$URL_MRTT_LINUX" "$mrtt_exe"
            download "$URL_MDTT_LINUX" "$mdtt_exe"
        fi
        if [ ! -f "$rovs_exe" ]; then
            step "RoVS core отсутствует в CI staging — скачиваю latest release"
            download "https://github.com/${REPO_ROVS}/releases/latest/download/${rovs_asset}" "$rovs_exe" \
                && download "$URL_ROVS_LATEST" "$latest_rovs" \
                || warn "RoVS core недоступен; установка продолжится без него"
        fi
        if [ "${#missing[@]}" -gt 0 ]; then
            fail "Не хватает файлов:"; for m in "${missing[@]}"; do echo "  $m" >&2; done; exit 1
        fi
    else
        download "https://github.com/${REPO_CSQTT}/releases/latest/download/${csqtt_asset}" "$csqtt_exe"
        download "https://github.com/${REPO_CSQTT}/releases/download/2026.09.17.17.36/${csqtt_asset}" "$csqtt219_exe"
        printf '%s' '2026.09.17.17.36' > "$latest_csqtt219"
        download "https://github.com/${REPO_CSQTTR}/releases/latest/download/${csqttr_asset}" "$csqttr_exe"
        download "$URL_CSQTTR_LATEST" "$latest_csqttr"
        # RoVS — best-effort: без него остальные протоколы продолжают работать.
        if download "https://github.com/${REPO_ROVS}/releases/latest/download/${rovs_asset}" "$rovs_exe" \
            && download "$URL_ROVS_LATEST" "$latest_rovs"; then
            :
        else
            rm -f "$rovs_exe" "$latest_rovs"
            warn "RoVS core недоступен; установка продолжится без него"
        fi
        download "$URL_LALUNE_ZIP"  "$lalune_zip"
        download "$URL_BACKEND_ZIP" "$backend_zip"
        download "$URL_LATEST_CSQTT" "$latest_csqtt"
        download "$URL_ICON"         "$icon_file"
        if [ "$tots_supported" = "1" ]; then
            download "$URL_TOTS_LINUX" "$tots_archive"
        else
            warn "ToTS: для $(uname -m) в указанном релизе нет desktop-бинарника; пропускаю"
        fi
        if [ "$mrtt_supported" = "1" ]; then
            download "$URL_MRTT_LINUX" "$mrtt_exe"
            download "$URL_MDTT_LINUX" "$mdtt_exe"
            download "$URL_MRTT_LATEST" "$mrtt_latest" || true
        else
            warn "MRTT: для $(uname -m) нет desktop-бинарника; пропускаю"
        fi
    fi
    ok "файлы готовы"

    mkdir -p "$APPDATA_DIR" "$APP_DIR"
    cp -f "$icon_file" "$ICON_PATH"

    step "Распаковываю LaLune-Linux.zip"
    unzip_overwrite "$lalune_zip" "$APP_DIR"

    local launcher
    launcher="$(find "$APP_DIR" -maxdepth 2 -type f -name 'LaLune' -exec test -x {} \; -print -quit || true)"
    [ -z "$launcher" ] && launcher="$(find "$APP_DIR" -maxdepth 2 -type f -name 'lalune' -exec test -x {} \; -print -quit || true)"
    [ -z "$launcher" ] && { fail "LaLune не найден"; exit 1; }
    chmod +x "$launcher"
    local wb_login
    wb_login="$(dirname "$launcher")/lalune-wb-chat-login"
    if [ -f "$wb_login" ]; then
        chmod +x "$wb_login"
    fi
    # Помощник MAX едет внутри LaLune-Linux.zip: без +x Chromium не запустится.
    local max_turn
    max_turn="$(dirname "$launcher")/lalune-max-turn"
    if [ -f "$max_turn" ]; then
        chmod +x "$max_turn"
    fi

    step "Распаковываю Backend-Linux.zip"
    unzip_overwrite "$backend_zip" "$APPDATA_DIR"
    find "$APPDATA_DIR" -maxdepth 1 -type f \
         \( -name 'LaLuneManager' -o -name 'lalune-backend' \) \
         -exec chmod +x {} \; 2>/dev/null || true

    step "Кладу CSQTT core"
    cp -f "$csqtt_exe" "${APPDATA_DIR}/csqtt-core"
    chmod +x "${APPDATA_DIR}/csqtt-core"
    cp -f "$csqtt219_exe" "${APPDATA_DIR}/csqtt-219"
    chmod +x "${APPDATA_DIR}/csqtt-219"

    step "Кладу CSQTTR core"
    cp -f "$csqttr_exe" "${APPDATA_DIR}/csqttr-core"
    chmod +x "${APPDATA_DIR}/csqttr-core"
    cp -f "$latest_csqttr" "${APPDATA_DIR}/LATEST.CSQTTR"

    if [ -f "$rovs_exe" ]; then
        step "Кладу RoVS core"
        cp -f "$rovs_exe" "${APPDATA_DIR}/rovs-core"
        chmod +x "${APPDATA_DIR}/rovs-core"
        if [ -f "$latest_rovs" ]; then
            cp -f "$latest_rovs" "${APPDATA_DIR}/LATEST.ROVS"
        fi
    else
        warn "RoVS core не установлен (нет ассета релиза)"
    fi


    if [ "$tots_supported" = "1" ]; then
        step "Кладу ToTS client"
        local tots_unpack="${TEMP_DIR}/tots-unpack"
        rm -rf "$tots_unpack"; mkdir -p "$tots_unpack"
        tar -xzf "$tots_archive" -C "$tots_unpack"
        local tots_bin; tots_bin="$(find "$tots_unpack" -type f -name 'tots-client' -print -quit)"
        [ -n "$tots_bin" ] || { fail "tots-client не найден в архиве"; exit 1; }
        cp -f "$tots_bin" "${APPDATA_DIR}/tots-client"
        chmod +x "${APPDATA_DIR}/tots-client"
        if [ -f "$tots_unpack/LATEST.ToTS" ]; then
            cp -f "$tots_unpack/LATEST.ToTS" "${APPDATA_DIR}/LATEST.ToTS"
        fi
    fi

    if [ "$mrtt_supported" = "1" ] && [ -f "$mrtt_exe" ]; then
        step "Кладу MRTT core"
        cp -f "$mrtt_exe" "${APPDATA_DIR}/mrtt-client"
        chmod +x "${APPDATA_DIR}/mrtt-client"
        if [ -f "$mdtt_exe" ]; then
            cp -f "$mdtt_exe" "${APPDATA_DIR}/mdtt-client"
            chmod +x "${APPDATA_DIR}/mdtt-client"
        fi
        if [ -f "$mrtt_latest" ]; then
            cp -f "$mrtt_latest" "${APPDATA_DIR}/LATEST.MRTT"
        fi
    fi

    step "Кладу LATEST-файлы"
    cp -f "$latest_csqtt" "${APPDATA_DIR}/LATEST.Csqtt"
    cp -f "$latest_csqtt219" "${APPDATA_DIR}/LATEST.CSQTT-2.1.9"

    step "Создаю ярлык в меню"
    install_desktop_entry "$launcher" "$ICON_PATH"

    step "Очищаю временные файлы"
    find "$TEMP_DIR" -maxdepth 1 -type f ! -name 'install.sh' -delete 2>/dev/null || true

    echo
    printf "${c_green}  LaLune установлен!${c_reset}\n"
    echo
    printf "  Приложение: %s\n" "$launcher"
    printf "  CSQTT:      %s\n" "${APPDATA_DIR}/csqtt-core"
    [ -f "${APPDATA_DIR}/rovs-core" ] && printf "  RoVS:       %s\n" "${APPDATA_DIR}/rovs-core"
    [ "$tots_supported" = "1" ] && printf "  ToTS:       %s\n" "${APPDATA_DIR}/tots-client"
    [ "$mrtt_supported" = "1" ] && printf "  MRTT:       %s\n" "${APPDATA_DIR}/mrtt-client"
    echo
}

main "$@"
