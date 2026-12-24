#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# LaLune installer для Linux (CSQTT + CSQTTR + ToTS).
#
# Использование:
#   ./install.sh           — скачивает всё из интернета
#   ./install.sh --ci      — использует /tmp/.la-lune_downloader/

set -euo pipefail

REPO_LALUNE="Endlad2/LaLune"
REPO_CSQTT="Endlad2/csqtt-core"
REPO_CSQTTR="Endlad2/csqttr-core"

URL_LALUNE_ZIP="https://github.com/${REPO_LALUNE}/releases/latest/download/LaLune-Linux.zip"
URL_BACKEND_ZIP="https://github.com/${REPO_LALUNE}/releases/latest/download/Backend-Linux.zip"
URL_ICON="https://raw.githubusercontent.com/${REPO_LALUNE}/refs/heads/main/icon.ico"
CSQTT_RELEASE="2026.12.24.14.05"
CSQTTR_RELEASE="2026.12.24.15.07"
CSQTT219_RELEASE="2026.09.17.17.36"
ROVS_RELEASE="2026.12.24.13.50.49"
TOTS_RELEASE="26.24.12.14.37"
TOTS_COMMIT="4a168f938958ff47f33c9eb34b567adc500f64d1"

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

download_verified() {
    local url="$1" dest="$2" sha="$3"
    if [ -f "$dest" ] && [ -n "$sha" ] &&
       printf '%s  %s\n' "$sha" "$dest" | sha256sum --check --status; then
        gray "уже есть: $(basename "$dest")"
        return 0
    fi
    rm -f "$dest"
    download "$url" "$dest"
    printf '%s  %s\n' "$sha" "$dest" | sha256sum --check
}

csqtt_sha() {
    case "$1" in
        client-linux-arm64) echo 8e286e1fb12ed56ea5d1e3342305cd24caff6269b091ab4c76af0d01353c65a0 ;;
        client-linux-armv7) echo 8a697886489d93d01336ab4f91fda481a8362316199cb20c77fbb93c11422862 ;;
        client-linux-i686)  echo 8365e761beaeba1b58693dc2634ae59f177a05f508a43923c34b667f8fcf9be9 ;;
        client-linux-x86_64) echo 0017973c71f08fed6f80e338caeca6f8bbade4cfc3002ede84323b8f0081a1a2 ;;
        *) return 1 ;;
    esac
}

csqttr_sha() {
    case "$1" in
        client-linux-arm64) echo 1de3bd67901c5ebd6157a95a1c669e69e1abf3140a420b085307d0d93b6b3e89 ;;
        client-linux-armv7) echo 91ba0ec0f6d7ffe2d46a623cb917b2cd3d804e48e2416d63003b67619b410c24 ;;
        client-linux-i686)  echo 1630706a06f3e9ab9073a0f094ae65d485b659c6bf4668438b040087c58b356f ;;
        client-linux-x86_64) echo 787045954f3611dc58ee7d884dc56d54a81040cea976e4db916a7ad0ed5c6337 ;;
        *) return 1 ;;
    esac
}

csqtt219_sha() {
    case "$1" in
        client-linux-arm64) echo 9a5b917665fda6ee7b3cf8439e3194d46c763f2305d188b4962caee69048ae31 ;;
        client-linux-armv7) echo b33f5868fbcab6b02350a9aeac70987f1226f3197f022d364cb805689b80218d ;;
        client-linux-i686)  echo 471ea34238d64d4a376414ae2e7b47446b16f226df66d7b2f30e402ad0af0caf ;;
        client-linux-x86_64) echo 0261aa52182e43c85735df67c26548137c33c223191ca442b8661fbda3f15bf5 ;;
        *) return 1 ;;
    esac
}

tots_linux_sha() {
    echo b960b136b6d6b102e799f804223175b738f9d93c078f624c0a9b9cfa63cc4078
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
Exec="${exec_path}" %u
MimeType=x-scheme-handler/lalune;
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
    if command -v xdg-mime >/dev/null 2>&1; then
        xdg-mime default lalune.desktop x-scheme-handler/lalune || true
    fi
}

main() {
    echo
    printf "${c_green}========================================${c_reset}\n"
    printf "${c_green}     LaLune Installer (Linux)          ${c_reset}\n"
    printf "${c_green}     CSQTT + CSQTTR + ToTS       ${c_reset}\n"
    printf "${c_green}========================================${c_reset}\n"
    echo

    local csqtt_asset
    csqtt_asset="$(detect_csqtt_asset)"
    gray "CSQTT:    $csqtt_asset"

    mkdir -p "$TEMP_DIR"

    step "Получаю файлы..."
    local suffix=""
    if [ "$csqtt_asset" = client-linux-arm64 ]; then suffix="-arm64"; fi
    local lalune_zip="${TEMP_DIR}/LaLune-Linux$suffix.zip"
    local backend_zip="${TEMP_DIR}/Backend-Linux$suffix.zip"
    local csqtt_exe="${TEMP_DIR}/${csqtt_asset}"
    local csqtt219_asset="${csqtt_asset}"
    local csqtt219_exe="${TEMP_DIR}/csqtt-219"
    local latest_csqtt219="${TEMP_DIR}/LATEST.CSQTT-2.1.9"
    local csqttr_asset="${csqtt_asset}"
    local csqttr_exe="${TEMP_DIR}/${csqttr_asset}"
    local latest_csqttr="${TEMP_DIR}/LATEST.CSQTTR"
    local latest_csqtt="${TEMP_DIR}/LATEST.Csqtt"
    local icon_file="${TEMP_DIR}/icon.ico"
    local tots_archive="${TEMP_DIR}/tots-client-x86_64-unknown-linux-gnu.tar.gz"
    local tots_supported=0
    case "$(uname -m)" in x86_64|amd64) tots_supported=1 ;; esac
    local tots_url="https://github.com/Endlad2/ToTS/releases/download/${TOTS_RELEASE}/tots-client-x86_64-unknown-linux-gnu.tar.gz"

    if [ "$CI_MODE" = "1" ]; then
        printf '%s' "$CSQTT_RELEASE" > "$latest_csqtt"
        printf '%s' "$CSQTTR_RELEASE" > "$latest_csqttr"
        printf '%s' "$CSQTT219_RELEASE" > "$latest_csqtt219"
        local missing=()
        for f in "$lalune_zip" "$backend_zip" "$csqtt_exe" "$csqtt219_exe" "$csqttr_exe" \
                 "$latest_csqtt" "$latest_csqtt219" "$latest_csqttr" "$icon_file"; do
            [ -f "$f" ] || missing+=("$f")
        done
        if [ "$tots_supported" = "1" ] && [ ! -f "$tots_archive" ]; then
            step "ToTS archive отсутствует в CI staging — скачиваю pinned release"
            download_verified "$tots_url" "$tots_archive" "$(tots_linux_sha)"
        elif [ "$tots_supported" = "1" ]; then
            printf '%s  %s\n' "$(tots_linux_sha)" "$tots_archive" | sha256sum --check --status ||
                { rm -f "$tots_archive"; download_verified "$tots_url" "$tots_archive" "$(tots_linux_sha)"; }
        fi
        if [ "${#missing[@]}" -gt 0 ]; then
            fail "Не хватает файлов:"; for m in "${missing[@]}"; do echo "  $m" >&2; done; exit 1
        fi
    else
        download_verified "https://github.com/${REPO_CSQTT}/releases/download/${CSQTT_RELEASE}/${csqtt_asset}" "$csqtt_exe" "$(csqtt_sha "$csqtt_asset")"
        download_verified "https://github.com/${REPO_CSQTT}/releases/download/${CSQTT219_RELEASE}/${csqtt219_asset}" "$csqtt219_exe" "$(csqtt219_sha "$csqtt219_asset")"
        printf '%s' "$CSQTT219_RELEASE" > "$latest_csqtt219"
        download_verified "https://github.com/${REPO_CSQTTR}/releases/download/${CSQTTR_RELEASE}/${csqttr_asset}" "$csqttr_exe" "$(csqttr_sha "$csqttr_asset")"
        printf '%s' "$CSQTT_RELEASE" > "$latest_csqtt"
        printf '%s' "$CSQTTR_RELEASE" > "$latest_csqttr"
        download "${URL_LALUNE_ZIP%.zip}$suffix.zip" "$lalune_zip"
        download "${URL_BACKEND_ZIP%.zip}$suffix.zip" "$backend_zip"
        download "$URL_ICON"         "$icon_file"
        if [ "$tots_supported" = "1" ]; then
            download_verified "$tots_url" "$tots_archive" "$(tots_linux_sha)"
        else
            warn "ToTS: для $(uname -m) в указанном релизе нет desktop-бинарника; пропускаю"
        fi
    fi
    local rovs_exe="$TEMP_DIR/rovs-${csqtt_asset}-${ROVS_RELEASE}"
    local rovs_sha
    case "$csqtt_asset" in
        client-linux-arm64) rovs_sha="4335d42bf7628965bd5ad39178bb188d94b2abcb977ede7bbd570f3c894464b0" ;;
        client-linux-armv7) rovs_sha="f2303862e91234023fe3e3d00ef2ea32dc6653b1da4c1c917d3021e93b564e4a" ;;
        client-linux-i686) rovs_sha="adb0db0df103b63d5d30bbd926915710183f5bddf053864f223357014c104c31" ;;
        client-linux-x86_64) rovs_sha="15803782b850f712b89d1d7784342da8b0255bfc4936fa75144837f1f31dd9c1" ;;
        *) fail "Нет RoVS для $csqtt_asset"; exit 1 ;;
    esac
    download_verified "https://github.com/Endlad2/RoVS/releases/download/${ROVS_RELEASE}/$csqtt_asset" "$rovs_exe" "$rovs_sha"

    local jorey_asset=""
    case "$(uname -m)" in
        x86_64|amd64) jorey_asset=lalune-jorey-linux-x86_64 ;;
        aarch64|arm64) jorey_asset=lalune-jorey-linux-aarch64 ;;
    esac
    if [ -n "$jorey_asset" ]; then
        local release_url="https://github.com/${REPO_LALUNE}/releases/latest/download"
        download "$release_url/$jorey_asset" "$TEMP_DIR/$jorey_asset"
        download "$release_url/LATEST.Jorey" "$TEMP_DIR/LATEST.Jorey"
        local soar_asset="${jorey_asset/lalune-jorey/lalune-soar}"
        download "$release_url/$soar_asset" "$TEMP_DIR/$soar_asset"
        download "$release_url/LATEST.Soar" "$TEMP_DIR/LATEST.Soar"
    fi

    ok "файлы готовы"

    mkdir -p "$APPDATA_DIR" "$APP_DIR"
    cp -f "$icon_file" "$ICON_PATH"
    if [ -n "$jorey_asset" ]; then
        install -m 755 "$TEMP_DIR/$jorey_asset" "$APPDATA_DIR/lalune-jorey"
        install -m 644 "$TEMP_DIR/LATEST.Jorey" "$APPDATA_DIR/LATEST.Jorey"
        install -m 755 "$TEMP_DIR/$soar_asset" "$APPDATA_DIR/lalune-soar"
        install -m 644 "$TEMP_DIR/LATEST.Soar" "$APPDATA_DIR/LATEST.Soar"
    fi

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
    step "Кладу RoVS core"
    install -m 755 "$rovs_exe" "${APPDATA_DIR}/rovs-core"
    printf '%s\n' "$ROVS_RELEASE" > "${APPDATA_DIR}/LATEST.RoVS"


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
        else
            printf '%s\n' "$TOTS_COMMIT" > "${APPDATA_DIR}/LATEST.ToTS"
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
    [ "$tots_supported" = "1" ] && printf "  ToTS:       %s\n" "${APPDATA_DIR}/tots-client"
    echo
}

main "$@"
