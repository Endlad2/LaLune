# Resolve the public HTTPS port without touching the service or firewall.
panel_public_port() {
  local public_port="$1" env_file="$2" ssh_port="$3" local_port="$4"
  if [ -z "$public_port" ]; then
    public_port=$(python3 - "$env_file" <<'PYPORT'
from pathlib import Path
from urllib.parse import urlsplit
import sys
file = Path(sys.argv[1])
for line in (file.read_text().splitlines() if file.exists() else []):
    if line.startswith("PANEL_PUBLIC_URL="):
        try:
            print(urlsplit(line.split("=", 1)[1]).port or 443)
        except ValueError:
            print(443)
        break
else:
    print(443)
PYPORT
)
  fi
  if ! [[ "$public_port" =~ ^[1-9][0-9]{0,4}$ ]] ||
     (( public_port > 65535 || public_port == 80 || public_port == ssh_port || public_port == local_port )); then
    echo 'Некорректный HTTPS-порт панели или конфликт с SSH/локальной службой.' >&2
    return 1
  fi
  printf '%s\n' "$public_port"
}

configure_https() {
  local name="$LALUNE_PANEL_NAME" acme=/var/www/lalune-acme
  local nginx_file=/etc/nginx/conf.d/lalune-panel.conf state=/etc/lalune-panel/https.env
  local public_port url cert cert_name candidate
  public_port=$(panel_public_port "${LALUNE_PANEL_PUBLIC_PORT:-}" /etc/lalune-panel/server.env "$ROVS_SSH_PORT" "$LALUNE_PANEL_PORT") || return 1
  url="https://$name"
  [ "$public_port" = 443 ] || url="$url:$public_port"
  if grep -Fxq "PANEL_PUBLIC_URL=$url" /etc/lalune-panel/server.env; then
    local existing_password
    existing_password=$(cat /etc/lalune-panel/admin.password)
    if ! { curl -fsS --max-time 10 --resolve "$name:$public_port:127.0.0.1" "$url/api/auth/mode" 2>/dev/null |
         python3 -c 'import json,sys; assert json.load(sys.stdin).get("password") is True' 2>/dev/null; } &&
       ! printf 'user = "admin:%s"\n' "$existing_password" | curl --config - -fsS --max-time 10 \
         --resolve "$name:$public_port:127.0.0.1" "$url/api/groups" |
         python3 -c 'import json,sys; assert isinstance(json.load(sys.stdin)["groups"], list)'; then
      echo 'Существующий HTTPS-маршрут LaLune не отвечает. Проверь прокси для этого адреса.'
      return 1
    fi
    printf 'LALUNE_PANEL|%s|%s|%s\n' "$(printf admin | base64 -w0)" \
      "$(printf '%s' "$existing_password" | base64 -w0)" "$(printf '%s' "$url" | base64 -w0)"
    return 0
  fi
  local -a identity verify
  if [ "$LALUNE_PANEL_TLS" = ip ]; then
    identity=(--preferred-profile shortlived --ip-address "$name")
    verify=(-verify_ip "$name")
  else
    identity=(-d "$name")
    verify=(-verify_hostname "$name")
  fi
  command -v apt-get >/dev/null || { echo 'Для автоматической настройки HTTPS нужен Debian или Ubuntu.'; return 1; }
  if ! command -v nginx >/dev/null || ! command -v htpasswd >/dev/null; then
    apt-get -o DPkg::Lock::Timeout=60 update
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y nginx apache2-utils
  fi
  local certbot=/opt/lalune-certbot/bin/certbot
  if [ ! -x "$certbot" ]; then
    python3 -m venv /opt/lalune-certbot
    /opt/lalune-certbot/bin/pip install 'certbot==5.11.0'
  fi
  install -d -m 0755 "$acme" /etc/letsencrypt/renewal-hooks/deploy
  local old="$work/nginx.old"
  if [ -f "$nginx_file" ]; then cp "$nginx_file" "$old"; fi
  apply_nginx() {
    local check
    if check=$(nginx -t 2>&1) && ! printf '%s' "$check" | grep -q 'conflicting server name'; then
      systemctl reload-or-restart nginx
    else
      printf '%s\n' "$check" >&2
      return 1
    fi
  }
  restore_nginx() {
    if [ -f "$old" ]; then cp "$old" "$nginx_file"; else rm -f -- "$nginx_file"; fi
    systemctl reload-or-restart nginx || true
  }
  http_vhost() {
    cat <<CONF
server {
    listen 80;
    server_name $name;
    location ^~ /.well-known/acme-challenge/ { root $acme; }
    location / { return $1; }
}
CONF
  }
  cert=
  for candidate in /etc/letsencrypt/live/*; do
    if [ -s "$candidate/cert.pem" ] && [ -s "$candidate/privkey.pem" ] &&
       [ -s "$candidate/fullchain.pem" ] && [ -s "$candidate/chain.pem" ] &&
       [ -f "/etc/letsencrypt/renewal/${candidate##*/}.conf" ] &&
       openssl verify "${verify[@]}" -untrusted "$candidate/chain.pem" "$candidate/cert.pem" >/dev/null 2>&1; then
      cert="$candidate"
      break
    fi
  done
  if [ -z "$cert" ]; then
    echo 'LALUNE_PROGRESS|94|Запрашиваем сертификат Let’s Encrypt…'
    http_vhost '404' > "$nginx_file"
    if ! apply_nginx; then restore_nginx; return 1; fi
    local challenge="$acme/.well-known/acme-challenge" probe attempt reply
    install -d -m 0755 "$acme/.well-known" "$challenge"
    # Wait for the new nginx workers to serve the actual challenge path.
    probe=$(openssl rand -hex 24)
    printf '%s' "$probe" > "$challenge/$probe"
    chmod 0644 "$challenge/$probe"
    for attempt in 1 2 3 4 5; do
      reply=$(curl --noproxy '*' -fs --max-time 3 --resolve "$name:80:127.0.0.1" \
        "http://$name/.well-known/acme-challenge/$probe" || true)
      [ "$reply" != "$probe" ] || break
      sleep 1
    done
    rm -f -- "$challenge/$probe"
    if [ "$reply" != "$probe" ]; then
      restore_nginx
      echo "Nginx не отдаёт проверочный файл для $name на порту 80. Проверь виртуальный хост и права на $challenge."
      return 1
    fi
    cert_name="lalune-$name"
    if ! "$certbot" certonly --non-interactive --agree-tos --register-unsafely-without-email \
          --webroot -w "$acme" --cert-name "$cert_name" "${identity[@]}" > "$work/certbot.log" 2>&1; then
      restore_nginx
      echo "Локальная проверка прошла. Certbot не смог получить сертификат для $name."
      if ! grep -Ei '^[[:space:]]*(Type|Detail|Domain):' "$work/certbot.log"; then
        head -n 3 "$work/certbot.log"
      fi
      return 1
    fi
    cert="/etc/letsencrypt/live/$cert_name"
  fi
  cert_name="${cert##*/}"
  local terminal_proxy='return 503;'
  if bash "$work/LaLune-Panel/install-terminal.sh" "$ROVS_SSH_PORT"; then
    terminal_proxy="proxy_pass http://127.0.0.1:$(cat /etc/lalune-panel/terminal.port)/;"
  else
    echo 'Панель будет доступна без терминала. Не удалось запустить ttyd.'
  fi
  local password bearer route_id
  route_id=$(openssl rand -hex 16)
  if [ ! -s /etc/lalune-panel/admin.password ]; then
    openssl rand -hex 20 > /etc/lalune-panel/admin.password
  fi
  password=$(cat /etc/lalune-panel/admin.password)
  printf '%s\n' "$password" | htpasswd -iBc "$work/lalune.htpasswd" admin
  install -m 0640 -o root -g www-data "$work/lalune.htpasswd" /etc/lalune-panel.htpasswd
  bearer=$(sed -n 's/^PANEL_TOKEN=//p' /etc/lalune-panel/server.env)
  [[ "$bearer" =~ ^[A-Za-z0-9_-]{24,}$ ]] || { restore_nginx; echo 'Некорректный внутренний токен панели.'; return 1; }
  {
    http_vhost "308 $url\$request_uri"
    cat <<CONF
server {
    listen $public_port ssl;
    server_name $name;
    ssl_certificate $cert/fullchain.pem;
    ssl_certificate_key $cert/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    access_log off;
    auth_basic "LaLune Panel";
    auth_basic_user_file /etc/lalune-panel.htpasswd;
    client_max_body_size 1m;
    add_header Strict-Transport-Security "max-age=86400" always;
    add_header X-LaLune-Route "$route_id" always;
    location / {
        proxy_set_header Authorization "Bearer $bearer";
        proxy_pass http://127.0.0.1:$LALUNE_PANEL_PORT;
    }
    location ^~ /terminal/ {
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Authorization "";
        proxy_read_timeout 3600s;
        $terminal_proxy
    }
    location ^~ /config/ {
        auth_basic off;
        proxy_set_header Authorization "";
        proxy_pass http://127.0.0.1:$LALUNE_PANEL_PORT;
    }
}
CONF
  } > "$nginx_file"
  chmod 600 "$nginx_file"
  if ! apply_nginx; then restore_nginx; return 1; fi
  check_panel_route() {
    local headers="$work/route.headers" attempt
    for attempt in 1 2 3 4 5; do
      if curl --silent --max-time 5 --dump-header "$headers" --output /dev/null "$@" "$url/" &&
         tr -d '\r' < "$headers" | grep -qiFx "x-lalune-route: $route_id" &&
         tr -d '\r' < "$headers" | grep -qiFx 'www-authenticate: Basic realm="LaLune Panel"'; then
        return 0
      fi
      [ "$attempt" -eq 5 ] || sleep 1
    done
    return 1
  }
  if ! check_panel_route --resolve "$name:$public_port:127.0.0.1"; then
    restore_nginx
    echo 'Локальный HTTPS-маршрут занят другим сайтом. Проверь server_name и listen в Nginx.'
    return 1
  fi
  if ! check_panel_route; then
    restore_nginx
    echo 'По публичному адресу открывается другой сайт или нет доступа к панели. Проверь DNS и HTTPS-маршрут в Nginx или внешнем прокси.'
    return 1
  fi
  if ! printf 'user = "%s"\n' "admin:$password" | curl --config - --silent --show-error --fail --max-time 10 \
       --resolve "$name:$public_port:127.0.0.1" "$url/api/groups" |
       python3 -c 'import json,sys; assert isinstance(json.load(sys.stdin)["groups"], list)'; then
    restore_nginx
    echo 'Панель не подтвердила авторизацию или API недоступен.'
    return 1
  fi
  printf 'LALUNE_CERT_NAME=%s\n' "$cert_name" > "$state"
  chmod 0600 "$state"
  cat >/etc/systemd/system/lalune-certbot-renew.service <<'UNIT'
[Unit]
Description=Renew LaLune Panel TLS certificate
After=network-online.target
[Service]
Type=oneshot
EnvironmentFile=/etc/lalune-panel/https.env
ExecStart=/opt/lalune-certbot/bin/certbot renew --quiet --cert-name ${LALUNE_CERT_NAME} --deploy-hook "/usr/bin/systemctl reload nginx"
UNIT
  cat >/etc/systemd/system/lalune-certbot-renew.timer <<'UNIT'
[Unit]
Description=Check LaLune Panel TLS certificate every 6 hours
[Timer]
OnCalendar=*-*-* 00,06,12,18:00:00
RandomizedDelaySec=600
Persistent=true
[Install]
WantedBy=timers.target
UNIT
  printf '%s\n' '#!/bin/sh' '/usr/bin/systemctl reload nginx' > /etc/letsencrypt/renewal-hooks/deploy/lalune-nginx
  chmod 755 /etc/letsencrypt/renewal-hooks/deploy/lalune-nginx
  systemctl daemon-reload
  systemctl enable --now lalune-certbot-renew.timer
  sed -i '/^PANEL_PUBLIC_URL=/d; /^PANEL_TERMINAL_URL=/d' /etc/lalune-panel/server.env
  printf 'PANEL_PUBLIC_URL=%s\n' "$url" >> /etc/lalune-panel/server.env
  if [[ "$terminal_proxy" == proxy_pass* ]]; then
    printf 'PANEL_TERMINAL_URL=%s/terminal/\n' "$url" >> /etc/lalune-panel/server.env
  fi
  systemctl restart lalune-panel.service
  printf 'LALUNE_PANEL|%s|%s|%s\n' "$(printf admin | base64 -w0)" \
         "$(printf '%s' "$password" | base64 -w0)" "$(printf '%s' "$url" | base64 -w0)"
}
