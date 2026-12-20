#!/usr/bin/env bash
set -euo pipefail
umask 077
[ "$(id -u)" -eq 0 ]
route=/etc/nginx/conf.d/lalune-panel.conf
settings=/etc/lalune-panel/server.env
if [ ! -f "$route" ] || [ ! -s /etc/lalune-panel/admin.password ]; then exit 0; fi
backup=$(mktemp -d /etc/lalune-panel/login-backup.XXXXXX)
cp -a "$route" "$backup/nginx.conf"
cp -a "$settings" "$backup/server.env"
rollback() {
  cp -a "$backup/nginx.conf" "$route"
  cp -a "$backup/server.env" "$settings"
  systemctl restart lalune-panel.service || true
  nginx -t && systemctl reload nginx || true
}
trap rollback EXIT
python3 - "$settings" "$route" <<'PY'
from pathlib import Path
import hashlib
import re
import secrets
import sys
settings, route = map(Path, sys.argv[1:])
env = settings.read_text()
config = route.read_text()
if 'auth_basic "LaLune Panel";' not in config and '/lalune-session-check' not in config:
    raise SystemExit("Конфиг HTTPS не распознан как управляемый LaLune")
password = Path("/etc/lalune-panel/admin.password").read_text().strip()
salt = secrets.token_bytes(16)
digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 310000).hex()
env = re.sub(r"(?m)^PANEL_LOGIN_HASH=.*\n?", "", env)
settings.write_text(env.rstrip() + f"\nPANEL_LOGIN_HASH={salt.hex()}:{digest}\n")
if '/lalune-session-check' not in config:
    config = re.sub(r'(?m)^[ \t]*auth_basic(?:_user_file)? [^;]+;\n', "", config)
    config = re.sub(r'(?m)^[ \t]*proxy_set_header Authorization "Bearer [^"]+";\n', "", config)
    port = re.search(r"(?m)^PANEL_PORT=(\d+)$", env)
    address = port.group(1) if port else "8080"
    auth = """    location = /lalune-session-check {
        internal;
        proxy_method GET;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header Authorization "";
        proxy_pass http://127.0.0.1:PORT/api/auth/session;
    }
"""
    marker = "    location ^~ /config/ {"
    if config.count(marker) != 1:
        raise SystemExit("Не найден служебный маршрут LaLune")
    config = config.replace(marker, auth.replace("PORT", address) + marker, 1)
    terminal = "    location ^~ /terminal/ {"
    if terminal in config:
        config = config.replace(terminal, terminal + "\n        auth_request /lalune-session-check;\n        proxy_set_header Cookie \"\";", 1)
    route.write_text(config)
PY
nginx -t
systemctl restart lalune-panel.service
port=$(sed -n 's/^PANEL_PORT=//p' "$settings")
curl -fsS --noproxy '*' --retry 5 --retry-connrefused --max-time 5 "http://127.0.0.1:${port:-8080}/api/auth/mode" |
  python3 -c 'import json,sys; assert json.load(sys.stdin).get("password") is True'
systemctl reload nginx
trap - EXIT
echo 'Вход теперь доступен на странице LaLune Panel.'
