set -eu
umask 077
[ "$(uname -m)" = x86_64 ] || { echo 'Для ToTS нужен Linux x64.' >&2; exit 1; }
action=install
if [ -s /etc/tots/server.env ]; then
  action=update
elif systemctl cat tots-server.service >/dev/null 2>&1; then
  echo 'У службы ToTS отсутствует /etc/tots/server.env.' >&2
  exit 1
else
  command -v ss >/dev/null || { echo 'На VPS нужен пакет iproute2.' >&2; exit 1; }
  pick_port() {
    local port=$2 end=$(($2 + 49)) skip=$3 listeners
    while [ "$port" -le "$end" ]; do
      listeners=$(ss -H -l"$1"n "sport = :$port") || return 1
      if [ "$port" != "$skip" ] && [ -z "$listeners" ]; then printf '%s\n' "$port"; return; fi
      port=$((port + 1))
    done
    echo "Свободный порт начиная с $2 не найден." >&2
    return 1
  }
  api=$(pick_port t 9080 0)
  rtc=$(pick_port tu 7800 "$api")
  turn=$(pick_port tu 7801 "$rtc")
  printf 'LALUNE_PROGRESS|15|ToTS: WebRTC %s, TURN %s, API %s\n' "$rtc" "$turn" "$api"
fi
work=$(mktemp -d)
trap 'rm -f -- "$work/install.sh"; rmdir -- "$work" 2>/dev/null || true' EXIT
echo 'LALUNE_PROGRESS|25|Загрузка пакета ToTS'
curl --disable -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 --output "$work/install.sh" --url 'https://raw.githubusercontent.com/Endlad2/ToTS/07b57604b55b12fa04376f37eb1df2a05f2a3562/scripts/install-server.sh'
test -s "$work/install.sh" || { echo 'Не удалось сохранить установщик ToTS.' >&2; exit 1; }
printf '%s  %s\n' 'ae613dccf06eab7ad4be73da5ede1c78325466091bc0f81b343f321e64d83703' "$work/install.sh" | sha256sum -c
bash "$work/install.sh"
restart_needed=false
if [ "$action" = install ]; then
  sed -i "s/^TOTS_PUBLIC_HOST=.*/TOTS_PUBLIC_HOST=$LALUNE_HOST/; s/^TOTS_API_LISTEN=.*/TOTS_API_LISTEN=127.0.0.1:$api/; s/^TOTS_WEBRTC_LISTEN=.*/TOTS_WEBRTC_LISTEN=0.0.0.0:$rtc/; s/^TOTS_TURN_LISTEN=.*/TOTS_TURN_LISTEN=0.0.0.0:$turn/" /etc/tots/server.env
  grep -Fxq "TOTS_PUBLIC_HOST=$LALUNE_HOST" /etc/tots/server.env
  restart_needed=true
fi
if [ "${LALUNE_RECORD_MANAGEMENT:-}" = 1 ]; then
  token=$(sed -n 's/^TOTS_ADMIN_TOKEN=//p' /etc/tots/server.env | tail -n 1)
  if [ -z "$token" ] || [ "$token" = '""' ] || [ "$token" = "''" ]; then
    sed -i '/^TOTS_ADMIN_TOKEN=/d' /etc/tots/server.env
    printf 'TOTS_ADMIN_TOKEN=%s\n' "$LALUNE_PANEL_PASSWORD" >> /etc/tots/server.env
    restart_needed=true
  fi
fi
if [ "$restart_needed" = true ]; then systemctl restart tots-server.service; fi
echo 'LALUNE_PROGRESS|85|Проверка службы ToTS'
systemctl is-active --quiet tots-server.service
printf 'LALUNE_RESULT|%s|none\n' "$action"
