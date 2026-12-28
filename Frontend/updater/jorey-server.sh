#!/usr/bin/env bash
set -euo pipefail
umask 077
host=${LALUNE_HOST:?}
[ "$(uname -m)" = x86_64 ] || { echo 'Для Jorey нужен Linux x64.' >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
echo 'LALUNE_PROGRESS|15|Загрузка Jorey'
curl --disable -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 \
  --url 'https://github.com/Endlad2/LaLune/releases/latest/download/lalune-jorey-linux-x86_64' \
  -o "$work/jorey"
test -s "$work/jorey"
chmod 0755 "$work/jorey"
getent passwd lalune-jorey >/dev/null || useradd --system --no-create-home --shell /usr/sbin/nologin lalune-jorey
install -d -m 0755 /opt/lalune-jorey
install -d -m 0750 -o lalune-jorey -g "$(id -gn lalune-jorey)" /etc/lalune-jorey /var/lib/lalune-jorey
install -m 0755 "$work/jorey" /opt/lalune-jorey/jorey
if [ ! -s /etc/lalune-jorey/psk ]; then /opt/lalune-jorey/jorey keygen > "$work/psk"; fi
if [ ! -s /etc/lalune-jorey/admin-token ]; then openssl rand -hex 32 > "$work/admin-token"; fi
if [ ! -s /etc/lalune-jorey/cert.pem ] || [ ! -s /etc/lalune-jorey/key.pem ]; then
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 3650 \
    -subj "/CN=$host" -addext "subjectAltName=IP:$host" \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
fi
for file in psk admin-token cert.pem key.pem; do
  if [ -s "$work/$file" ]; then install -m 0600 -o lalune-jorey -g "$(id -gn lalune-jorey)" "$work/$file" "/etc/lalune-jorey/$file"; fi
done
chown -R lalune-jorey:"$(id -gn lalune-jorey)" /etc/lalune-jorey /var/lib/lalune-jorey
cat > /etc/systemd/system/lalune-jorey.service <<UNIT
[Unit]
Description=LaLune Jorey server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=lalune-jorey
Group=lalune-jorey
ExecStart=/opt/lalune-jorey/jorey server --wss 0.0.0.0:4141 --https 0.0.0.0:4142 --cert /etc/lalune-jorey/cert.pem --key /etc/lalune-jorey/key.pem --psk-file /etc/lalune-jorey/psk --admin-listen 127.0.0.1:4140 --admin-token-file /etc/lalune-jorey/admin-token --registry /var/lib/lalune-jorey/clients.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/lib/lalune-jorey

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now lalune-jorey.service
systemctl restart lalune-jorey.service
for i in $(seq 1 20); do
  if timeout 1 bash -c 'cat < /dev/null > /dev/tcp/127.0.0.1/4140' 2>/dev/null && systemctl is-active --quiet lalune-jorey.service; then break; fi
  sleep 0.25
done
systemctl is-active --quiet lalune-jorey.service
printf 'LALUNE_RESULT|install|none\n'
