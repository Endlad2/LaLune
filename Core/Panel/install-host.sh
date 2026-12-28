#!/usr/bin/env bash
set -euo pipefail
umask 077

[ "$(id -u)" -eq 0 ] || { echo 'Запусти установщик через sudo.' >&2; exit 1; }
command -v systemctl >/dev/null
dir=$(cd -- "$(dirname -- "$0")" && pwd)
web="$dir/build/web"
[ -s "$web/main.dart.js" ] || { echo 'В пакете отсутствует собранный веб-интерфейс.' >&2; exit 1; }
test -f "$dir/../../Frontend/updater/rovs-server.sh" || test -f "$dir/cores/rovs-server.sh"
cores="$dir/cores"
[ -d "$cores" ] || cores="$dir/../../Frontend/updater"
for cmd in python3 sudo visudo openssl curl; do command -v "$cmd" >/dev/null || { echo "Установи $cmd." >&2; exit 1; }; done
app=/opt/lalune-panel
install -d -m 755 "$app" "$app/web" /usr/local/libexec/lalune-panel
install -d -m 755 /var/lib/lalune-panel
install -d -m 700 /var/lib/lalune-panel/system /etc/lalune-panel
id lalune-panel >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin lalune-panel
install -d -m 700 -o lalune-panel -g "$(id -gn lalune-panel)" /var/lib/lalune-panel/data
install -m 755 "$dir/server/lalune-panel-host" /usr/local/libexec/lalune-panel-host
for name in rovs tots mrtt jorey csqttr; do
  install -m 644 "$cores/$name-server.sh" "/usr/local/libexec/lalune-panel/$name-server.sh"
done
# Keep the port of deployments migrated before PANEL_PORT was supported.
envfile=/etc/lalune-panel/server.env
if [ -f "$envfile" ] && [ -f "$app/panel.py" ] && ! grep -q '^PANEL_PORT=' "$envfile"; then
  previous_port=$(sed -nE 's/.*create_server\(\(os.environ.get\("PANEL_BIND", "[^"]+"\), ([0-9]+)\).*/\1/p' "$app/panel.py")
  if [[ "$previous_port" =~ ^[0-9]{1,5}$ ]] && (( previous_port > 0 && previous_port <= 65535 )); then
    printf 'PANEL_PORT=%s\n' "$previous_port" >> "$envfile"
  fi
fi
install -m 644 "$dir/server/panel.py" "$dir/server/host_info.py" "$app/"
cp -a "$web/." "$app/web/"
chmod -R a+rX "$app/web"
python3 -m venv "$app/venv"
"$app/venv/bin/pip" install -r "$dir/server/requirements.txt"
chmod -R a+rX "$app/venv"
envfile=/etc/lalune-panel/server.env
if [ ! -e "$envfile" ]; then
  printf 'PANEL_TOKEN=%s\n' "$(openssl rand -hex 32)" > "$envfile"
fi
sudoers=$(mktemp)
trap 'rm -f -- "$sudoers"' EXIT
printf '%s\n' 'lalune-panel ALL=(root) NOPASSWD: /usr/local/libexec/lalune-panel-host *' > "$sudoers"
visudo -cf "$sudoers"
install -m 0440 "$sudoers" /etc/sudoers.d/lalune-panel
cat > /etc/systemd/system/lalune-panel.service <<'UNIT'
[Unit]
Description=LaLune Panel
After=network-online.target

[Service]
User=lalune-panel
WorkingDirectory=/opt/lalune-panel
Environment=PANEL_BIND=127.0.0.1 PANEL_HOST_CONTROL=1 PANEL_DATABASE=/var/lib/lalune-panel/data/panel.sqlite3 PANEL_WEB=/opt/lalune-panel/web
EnvironmentFile=/etc/lalune-panel/server.env
ExecStart=/opt/lalune-panel/venv/bin/python /opt/lalune-panel/panel.py
Restart=on-failure
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable lalune-panel.service
systemctl restart lalune-panel.service
systemctl is-active --quiet lalune-panel.service
port=$(sed -n 's/^PANEL_PORT=//p' "$envfile")
echo "LaLune Panel: http://127.0.0.1:${port:-8080}"
if [ -f /etc/nginx/conf.d/lalune-panel.conf ] && grep -q '^PANEL_PUBLIC_URL=https://' "$envfile"; then
  ssh_port=$(/usr/sbin/sshd -T 2>/dev/null | awk '$1 == "port" { print $2; exit }') || ssh_port=22
  if ! bash "$dir/install-terminal.sh" "${ssh_port:-22}" --existing-nginx; then
    echo 'Панель обновлена. Встроенный терминал не удалось подключить к HTTPS.' >&2
  fi
  bash "$dir/install-login.sh"
fi
echo 'Токен входа хранится в /etc/lalune-panel/server.env'
if [ "${1:-}" != "--defer-cores" ]; then
  bash "$dir/install-cores.sh" "${1:-}"
fi
