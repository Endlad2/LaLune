#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# openwrt.sh — установщик LaLune для OpenWRT (aarch64, x86_64, i386, mips/mipsel, arm).
# Backend-бинарники уже содержат CSQTT, CSQTTR и CSQTT 2.1.9.

set -e

BACKEND_BASE="https://github.com/Endlad2/LaLune/releases/latest/download"
BACKEND_URL=""
LUCI_APP_URL="$BACKEND_BASE/luci-app-lalune.tar.gz"
BACKEND_NAME="lalune-openwrt-backend"

APP_DIR="${HOME}/.la-lune"
BACKEND_PATH="${APP_DIR}/${BACKEND_NAME}"
BACKEND_PID="${APP_DIR}/backend.pid"
BACKEND_LOG="${APP_DIR}/LaLuneManager.log"

FORCE=0
MODE="install"
for arg in "$@"; do
    case "$arg" in
        --force|-f) FORCE=1 ;;
        --stop)     MODE="stop" ;;
        --status)   MODE="status" ;;
        -h|--help)
            printf '%s\n' 'Установка LaLune на OpenWrt: sh openwrt.sh [--force|--stop|--status]'
            exit 0 ;;
        *) printf 'Неизвестный параметр: %s\n' "$arg" >&2; exit 2 ;;
    esac
done

log()  { printf "[openwrt] %s\n" "$*"; }
warn() { printf "[openwrt][WARN] %s\n" "$*" >&2; }
fail() { printf "[openwrt][ERROR] %s\n" "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

update_packages() {
    if [ "$PKG_UPDATED" -eq 0 ]; then
        "$1" update </dev/null || return 1
        PKG_UPDATED=1
    fi
}

PKG_UPDATED=0
install_packages() {
    if have apk; then
        update_packages apk && apk add "$@" </dev/null
    elif have opkg; then
        update_packages opkg && opkg install "$@" </dev/null
    else
        return 1
    fi
}

install_package() { install_packages "$1"; }

download() {
    url="$1"; dest="$2"; tmp="${dest}.part"
    rm -f "$tmp"
    log "download: $url"
    if ! (
        if have curl; then
            curl -fL --retry 3 --retry-delay 2 --connect-timeout 30 --max-time 300 -o "$tmp" "$url"
        elif have wget; then
            wget -O "$tmp" "$url"
        elif have uclient-fetch; then
            uclient-fetch -O "$tmp" "$url"
        else
            fail "нужен curl, wget или uclient-fetch"
        fi
    ) </dev/null || [ ! -s "$tmp" ]; then
        rm -f "$tmp"
        fail "не удалось скачать $url"
    fi
    mv -f "$tmp" "$dest"
}

is_backend_binary() {
    [ -s "$1" ] && [ "$(head -c 4 "$1")" = "$(printf '\177ELF')" ]
}

read_pid() {
    [ -f "$BACKEND_PID" ] || return 1
    pid=$(cat "$BACKEND_PID" 2>/dev/null) || return 1
    case "$pid" in
        ''|0*|1|*[!0-9]*) return 1 ;;
    esac
    running_exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || return 1
    app_dir=$(readlink -f "$APP_DIR") || return 1
    case "$running_exe" in
        "$app_dir/$BACKEND_NAME"|"$app_dir/$BACKEND_NAME (deleted)") ;;
        *) return 1 ;;
    esac
    echo "$pid"
}

stop_backend() {
    pid=$(read_pid 2>/dev/null || true)
    if [ -n "$pid" ]; then
        log "останавливаю backend (PID=$pid)"
        kill "$pid" 2>/dev/null || true
        i=0
        while [ $i -lt 6 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.5; i=$((i+1)); done
        kill -0 "$pid" 2>/dev/null && { warn "SIGKILL"; kill -9 "$pid" 2>/dev/null || true; }
    fi
    rm -f "$BACKEND_PID"
}

case "$MODE" in
    stop) stop_backend; log "stopped."; exit 0 ;;
    status)
        pid=$(read_pid 2>/dev/null || true)
        if [ -n "$pid" ]; then
            echo "LaLune OpenWRT backend: running (PID=$pid)"
        else
            echo "LaLune OpenWRT backend: not running"
        fi
        exit 0 ;;
esac

# Выбор сборки backend по архитектуре пакетов OpenWrt (DISTRIB_ARCH).
# Статический musl-бинарник один на архитектуру (не на SoC): mt7621, mt76x8,
# ath79 и т.д. используют одну и ту же сборку. Функция проверяется в CI.
lalune_abi() {
    case "${1:-}" in
        aarch64_*) echo aarch64 ;;
        x86_64) echo x86_64 ;;
        # i386 build needs SSE2 (pentium4 class); pentium-mmx is not supported.
        i386_pentium-mmx) return 1 ;;
        i386_*) echo i386 ;;
        # mips32r1 (Broadcom bmips) не поддерживается: сборки под mips32r2.
        mipsel_mips32|mips_mips32) return 1 ;;
        mipsel_*) echo ramips ;;
        mips_*) echo mips ;;
        arm_cortex-a5*|arm_cortex-a7*|arm_cortex-a8*|arm_cortex-a9*|arm_cortex-a15*|arm_cortex-a17*|arm_cortex-a53*|arm_cortex-a72*|arm_neoverse*) echo armv7 ;;
        arm_*) echo armv5 ;;
        *) return 1 ;;
    esac
}

[ -r /etc/openwrt_release ] || fail "Этот скрипт устанавливает LaLune на роутер с OpenWrt"
[ "$(id -u)" -eq 0 ] || fail "Запустите установщик от root на роутере"
unset DISTRIB_TARGET DISTRIB_ARCH
. /etc/openwrt_release
abi=$(lalune_abi "${DISTRIB_ARCH:-}") || fail "Неподдерживаемая архитектура OpenWrt: ${DISTRIB_TARGET:-?} (${DISTRIB_ARCH:-?})"
case "$abi" in
    aarch64) BACKEND_URL="$BACKEND_BASE/lalune-openwrt-backend" ;;
    *) BACKEND_URL="$BACKEND_BASE/lalune-openwrt-backend-$abi" ;;
esac
log "router: ${DISTRIB_TARGET:-?} ($DISTRIB_ARCH) -> build $abi"

log "app dir: $APP_DIR"
mkdir -p "$APP_DIR"
stage=$(mktemp -d "$APP_DIR/.install.XXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
LUCI_APP_ARCHIVE="$stage/luci-app-lalune.tar.gz"

download "$LUCI_APP_URL" "$LUCI_APP_ARCHIVE"
tar -tzf "$LUCI_APP_ARCHIVE" >/dev/null || fail "архив luci-app-lalune повреждён"

if [ "$FORCE" -eq 1 ] || ! is_backend_binary "$BACKEND_PATH"; then
    download "$BACKEND_URL" "$stage/$BACKEND_NAME"
    is_backend_binary "$stage/$BACKEND_NAME" \
        || fail "скачанный backend не является ELF-бинарником"
    chmod 755 "$stage/$BACKEND_NAME"
fi

# Runtime requirements: the backend creates lalune0 and installs policy routing
# plus native nftables NAT for router/LAN traffic.
if ! ip -N -4 rule show >/dev/null 2>&1; then
    install_package ip-full || true
fi
ip -N -4 rule show >/dev/null 2>&1 || fail "установите ip-full для policy routing"

if [ ! -c /dev/net/tun ]; then
    install_package kmod-tun || true
    have modprobe && modprobe tun || true
fi
[ -c /dev/net/tun ] || fail "установите kmod-tun для TUN"

# firewall4 pulls in nftables-json and the matching kernel NAT modules.
install_packages firewall4 rpcd luci-light uclient-fetch jsonfilter \
    || fail "не удалось установить nftables/NAT/LuCI зависимости; проверьте feeds и совпадение kmod с ядром"
have nft || fail "пакет nftables установлен, но команда nft не найдена"
nft list tables >/dev/null 2>&1 || fail "nft не может обращаться к netfilter; проверьте kmod-nft-core/kmod-nft-nat"

# Probe the actual kernel masquerade target before starting the VPN.
if ! nft -c -f - <<NFT
table ip lalune_probe_$$ {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "lo" masquerade
    }
}
NFT
then
    fail "ядро не поддерживает nft masquerade; установите kmod-nf-nat и kmod-nft-nat именно для текущего kernel"
fi

install_luci_panel() {
    log "installing LuCI panel and authenticated rpcd API bridge"
    tar -xzf "$LUCI_APP_ARCHIVE" -C /
    chmod 755 /usr/libexec/rpcd/lalune
    /etc/init.d/rpcd restart || fail "не удалось перезапустить rpcd для LuCI"
    /etc/init.d/uhttpd enable || fail "не удалось включить uhttpd"
    /etc/init.d/uhttpd restart || fail "не удалось перезапустить uhttpd для LuCI"
    log "LuCI panel installed: Services -> LaLune VPN"
}
install_luci_panel

if ! have nohup; then
    install_package coreutils-nohup || true
fi
have nohup || fail "установите coreutils-nohup"

stop_backend

ping_backend() {
    uclient-fetch -T 2 -O "$stage/ping.json" http://127.0.0.1:1062/ping >/dev/null 2>&1 &&
        [ "$(jsonfilter -i "$stage/ping.json" -e '@.ok')" = true ] &&
        [ "$(jsonfilter -i "$stage/ping.json" -e '@.platform')" = openwrt ]
}

if ping_backend; then
    fail "API LaLune уже отвечает на порту 1062. Остановите другой экземпляр перед установкой"
fi

if [ -f "$stage/$BACKEND_NAME" ]; then
    mv -f "$stage/$BACKEND_NAME" "$BACKEND_PATH"
fi
chmod 755 "$BACKEND_PATH"

log "запускаю backend..."
cd "$APP_DIR"
nohup "$BACKEND_PATH" >>"$BACKEND_LOG" 2>&1 </dev/null &
new_pid=$!
echo "$new_pid" > "$BACKEND_PID"

attempt=0
while [ "$attempt" -lt 15 ]; do
    kill -0 "$new_pid" 2>/dev/null || break
    if ping_backend && [ "$(read_pid)" = "$new_pid" ]; then
        log "backend запущен (PID=$new_pid)"
        log "API: http://127.0.0.1:1062/ping"
        exit 0
    fi
    sleep 1
    attempt=$((attempt + 1))
done

stop_backend
tail -n 30 "$BACKEND_LOG" >&2 || true
fail "backend не ответил на /ping. Журнал: $BACKEND_LOG"
