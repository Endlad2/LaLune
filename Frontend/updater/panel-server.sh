#!/usr/bin/env bash
set -euo pipefail
umask 077
[ -d /run/systemd/system ] || { echo 'На VPS требуется systemd.'; exit 1; }
if ! command -v curl >/dev/null || ! command -v sudo >/dev/null ||
   ! command -v openssl >/dev/null || ! python3 -c 'import ensurepip' 2>/dev/null; then
  echo 'LALUNE_PROGRESS|10|Устанавливаем зависимости…'
  command -v apt-get >/dev/null || { echo 'Нужны curl, sudo, openssl и Python с venv.'; exit 1; }
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o DPkg::Lock::Timeout=60 update
  apt-get -o DPkg::Lock::Timeout=60 install -y curl ca-certificates sudo openssl python3-venv
fi
exec 9>/run/lock/lalune-panel-install.lock
flock -n 9 || { echo 'Панель уже устанавливается.'; exit 1; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
echo 'LALUNE_PROGRESS|30|Скачиваем LaLune Panel…'
curl -fLsS --proto '=https' --max-time 240 --retry 2 'https://github.com/mikhail384/LaLune1/releases/download/lalune-panel-preview-10/LaLune-Panel-vps-preview-10.tar.gz' -o "$work/panel.tar.gz"
printf '%s  %s\n' '8343237646be0a2c45f2773bd459e7953af04befb8311f1629f83613e3aaa0cc' "$work/panel.tar.gz" | sha256sum -c
tar -xzf "$work/panel.tar.gz" -C "$work"
# Embedded Core/Panel/install-terminal.sh overrides the pinned preview installer.
printf '%s' '__TERMINAL_INSTALLER__' | base64 -d > "$work/LaLune-Panel/install-terminal.sh"
mode=install
[ ! -f /etc/lalune-panel/server.env ] || mode=update
echo 'LALUNE_PROGRESS|65|Настраиваем службу панели…'
bash "$work/LaLune-Panel/install-host.sh" --defer-cores
echo 'LALUNE_PROGRESS|90|Проверяем ответ панели…'
LALUNE_PANEL_PORT=$(sed -n 's/^PANEL_PORT=//p' /etc/lalune-panel/server.env)
LALUNE_PANEL_PORT=${LALUNE_PANEL_PORT:-8080}
curl --noproxy '*' -fs --retry 5 --retry-connrefused --max-time 5 "http://127.0.0.1:$LALUNE_PANEL_PORT/health" |
  python3 -c 'import json,sys; assert json.load(sys.stdin) == {"status": "ok"}'
if [ -n "${LALUNE_PANEL_NAME:-}" ]; then
  configure_https
  bash "$work/LaLune-Panel/install-login.sh"
else
  token=$(sed -n 's/^PANEL_TOKEN=//p' /etc/lalune-panel/server.env)
  [ "${#token}" -ge 24 ] || { echo 'Не удалось прочитать токен панели.'; exit 1; }
  printf 'LALUNE_PANEL||%s|\n' "$(printf '%s' "$token" | base64 -w0)"
fi
echo 'LALUNE_PROGRESS|99|Запускаем установку ядер…'
if ! bash "$work/LaLune-Panel/install-cores.sh" "$LALUNE_HOST"; then
  echo 'Панель запущена, но очередь установки ядер не удалось запустить. Проверь журнал.'
fi
printf 'LALUNE_RESULT|%s|%s\n' "$mode" "$LALUNE_PANEL_PORT"
