#!/usr/bin/env bash
set -euo pipefail
umask 077
host=${LALUNE_HOST:?}
[ "$(uname -m)" = x86_64 ] || { echo 'Для CSQTT/CSQTTR нужен Linux x64.' >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
echo 'LALUNE_PROGRESS|15|Загрузка CSQTT / CSQTTR'
curl --disable -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 \
  --url 'https://raw.githubusercontent.com/Endlad2/csqttr-core/9a8c6ab/app/src/main/assets/deploy.sh' \
  -o "$work/deploy.sh"
printf '%s  %s\n' 'd09b530950295aecbc29e381911c5f4283ce859bc407221e464519d53cf7cf87' "$work/deploy.sh" | sha256sum -c
curl --disable -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 240 \
  --url 'https://github.com/Endlad2/swg-panel/releases/download/csqtt-2.5.3/server-linux-amd64' \
  -o "$work/csqtt"
printf '%s  %s\n' '187224d969df4af93555ab5838945eedf3c8bef907d285782348f11c5bc00c4c' "$work/csqtt" | sha256sum -c
install -m 0755 "$work/csqtt" /tmp/.csqtt-upload-server
cat > /tmp/.csqtt-upload-web.env <<ENV
CSQTT_WEB_USER=admin
CSQTT_WEB_PASS=$LALUNE_PANEL_PASSWORD
CSQTT_PUBLIC_IP=$host
ENV
cat > /tmp/.csqtt-upload-overrides.json <<JSON
{"main_password":"$LALUNE_TUNNEL_PASSWORD"}
JSON
chmod 0600 /tmp/.csqtt-upload-web.env /tmp/.csqtt-upload-overrides.json
env CSQTT_INSTANCE=side CSQTT_PEER_PORT=46100 CSQTT_WEB_PORT=46102 CSQTT_SSH_PORT=22 \
  CSQTT_PUBLIC_IP="$host" CSQTT_DEPLOY_MODE=systemd \
  bash "$work/deploy.sh" install
printf 'LALUNE_RESULT|install|46102\n'
