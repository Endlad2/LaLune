#!/usr/bin/env bash
set -euo pipefail
umask 077
[ "$(id -u)" -eq 0 ] || { echo 'Запусти установщик через sudo.' >&2; exit 1; }
settings=/etc/lalune-panel/server.env
port=$(sed -n 's/^PANEL_PORT=//p' "$settings")
token=$(sed -n 's/^PANEL_TOKEN=//p' "$settings")
[[ "$token" =~ ^[A-Za-z0-9_-]{24,}$ ]] || { echo 'Не удалось прочитать внутренний токен панели.' >&2; exit 1; }
host="${1:-}"
if [ -z "$host" ] && ! grep -q '^PANEL_PUBLIC_URL=https://' "$settings"; then
  host=$(hostname -I | python3 -c '
import ipaddress, sys
for value in sys.stdin.read().split():
    ip = ipaddress.ip_address(value)
    if ip.version == 4 and ip.is_global:
        print(ip)
        break
')
fi
api="http://127.0.0.1:${port:-8080}/api/host/install"
authorization() { printf 'header = "Authorization: Bearer %s"\n' "$token"; }
current=$(authorization | curl --config - -fsS --noproxy '*' --retry 5 --retry-connrefused --max-time 8 "$api")
if printf '%s' "$current" | python3 -c 'import json,sys; sys.exit(json.load(sys.stdin).get("state") != "running")'; then
  echo 'Установка ядер уже запущена. Ход работы доступен во вкладке «Ядра».'
  exit 0
fi
payload=$(python3 -c 'import json,sys; print(json.dumps({"protocol":"all","host":sys.argv[1]}))' "$host")
result=$(authorization | curl --config - -sS --noproxy '*' --max-time 12 \
  -H 'Content-Type: application/json' --data "$payload" "$api")
printf '%s' "$result" | python3 -c '
import json, sys
result = json.load(sys.stdin)
if "items" not in result:
    sys.exit(result.get("error", "Не удалось запустить установку ядер"))
print("Панель запустила установку: " + ", ".join(item["protocol"] for item in result["items"]))
print("Ход работы доступен во вкладке «Ядра».")
'
