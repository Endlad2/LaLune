set -euo pipefail
umask 077
[ "$(id -u)" -eq 0 ] || { echo 'Запусти установщик через sudo.' >&2; exit 1; }
ssh_port=${1:-22}
[[ "$ssh_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$ssh_port >= 1 && 10#$ssh_port <= 65535 ))
ssh_port=$((10#$ssh_port))
if ! command -v ttyd >/dev/null; then
  command -v apt-get >/dev/null || { echo 'Установи пакет ttyd.' >&2; exit 1; }
  apt-get -o DPkg::Lock::Timeout=60 update
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y ttyd
fi
gateway=$(command -v ttyd)
test -x /usr/bin/ssh
test -f /etc/lalune-panel/server.env
case "$gateway" in
  /usr/bin/ttyd|/usr/local/bin/ttyd) ;;
  *) echo 'ttyd должен быть установлен в системный каталог.' >&2; exit 1 ;;
esac
account=lalune-terminal
id "$account" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$account"
known=/etc/lalune-terminal-hosts
temporary=$(mktemp)
trap 'rm -f -- "$temporary"' EXIT
authority=127.0.0.1
[ "$ssh_port" -eq 22 ] || authority="[127.0.0.1]:$ssh_port"
for key in /etc/ssh/ssh_host_*_key.pub; do
  [ -r "$key" ] || continue
  read -r algo data _ < "$key"
  printf '%s %s %s\n' "$authority" "$algo" "$data" >> "$temporary"
done
test -s "$temporary"
install -m 644 "$temporary" "$known"
port_file=/etc/lalune-panel/terminal.port
port=$(cat "$port_file" 2>/dev/null || true)
if ! [[ "$port" =~ ^[1-9][0-9]{3,4}$ ]] || ! systemctl is-active --quiet lalune-terminal.service ||
   ! grep -qF -- " -p $port -m " /etc/systemd/system/lalune-terminal.service; then
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
fi
cat > /etc/systemd/system/lalune-terminal.service <<UNIT
[Unit]
Description=LaLune loopback SSH terminal
After=network-online.target

[Service]
User=$account
WorkingDirectory=/tmp
ExecStart=$gateway -i 127.0.0.1 -p $port -m 4 -W -O /usr/bin/ssh -tt -p $ssh_port -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$known root@127.0.0.1
NoNewPrivileges=true
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable lalune-terminal.service
systemctl restart lalune-terminal.service
systemctl is-active --quiet lalune-terminal.service
curl --noproxy '*' -fsS --retry 5 --retry-connrefused --max-time 5 "http://127.0.0.1:$port/"  > "$temporary"
grep -qiE '<title>ttyd([^<]*)</title>' "$temporary"
systemctl is-active --quiet lalune-terminal.service
echo "$port" > "$port_file"
echo "Терминал готов на внутреннем адресе 127.0.0.1:$port."

if [ "${2:-}" = "--existing-nginx" ]; then
  settings=/etc/lalune-panel/server.env
  route=/etc/nginx/conf.d/lalune-panel.conf
  origin=$(sed -n 's/^PANEL_PUBLIC_URL=//p' "$settings")
  [[ "$origin" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]
  grep -Eq '^[[:space:]]*auth_basic "LaLune Panel";|location = /lalune-session-check' "$route"
  if ! grep -qF "proxy_pass http://127.0.0.1:$port/;" "$route"; then
    test "$(grep -cF '    location ^~ /config/ {' "$route")" -eq 1
    backup=$(mktemp -d /etc/lalune-panel/terminal-backup.XXXXXX)
    cp -a "$route" "$backup/route.conf"
    python3 - "$route" "$port" <<-'PY'
	from pathlib import Path
	import sys
	file = Path(sys.argv[1])
	import re
	config = re.sub(r"(?ms)^    location \^~ /terminal/ \{.*?^    \}\n", "", file.read_text())
	assert "location ^~ /terminal/" not in config
	proxy = '''    location ^~ /terminal/ {
	        proxy_http_version 1.1;
	        proxy_set_header Host $host;
	        proxy_set_header Upgrade $http_upgrade;
	        proxy_set_header Connection "upgrade";
	        proxy_set_header Authorization "";
	        proxy_read_timeout 3600s;
	        proxy_pass http://127.0.0.1:7681/;
	    }
	'''
	proxy = proxy.replace(":7681/", ":" + sys.argv[2] + "/")
	if "location = /lalune-session-check" in config:
	    marker = "    location ^~ /terminal/ {"
	    proxy = proxy.replace(marker, marker + '\n        auth_request /lalune-session-check;\n        proxy_set_header Cookie "";', 1)
	file.write_text(config.replace("    location ^~ /config/ {", proxy + "    location ^~ /config/ {", 1))
PY
    if ! nginx -t || ! systemctl reload nginx; then
      cp -a "$backup/route.conf" "$route"
      systemctl reload nginx || true
      exit 1
    fi
  fi
  sed -i '/^PANEL_TERMINAL_URL=/d' "$settings"
  printf 'PANEL_TERMINAL_URL=%s/terminal/\n' "$origin" >> "$settings"
  systemctl restart lalune-panel.service
fi
