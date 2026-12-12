"""LaLune Panel HTTP API and subscription pages."""
import base64
import contextlib
import datetime as dt
import hmac
import html
import io
import ipaddress
import json
import mimetypes
import os
from pathlib import Path
import re
import secrets
import sqlite3
import ssl
import urllib.error
import urllib.parse as url
import urllib.request
import uuid
from http import HTTPStatus as HTTP
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROTOCOLS = ("RoVS", "CSQTTR", "ToTS", "Jorey")
FIELDS = {
    "RoVS": ("url", "token", "host", "port", "hashes", "caPem"),
    "CSQTTR": ("url", "token", "host", "port", "hashes", "caPem"),
    "ToTS": ("url", "token", "provider", "providerData"),
    "Jorey": ("url", "token", "wss", "https", "tlsName", "caPem"),
}
SECRET_FIELDS = {"token", "providerData"}
NOW = lambda: dt.datetime.now(dt.timezone.utc)
MAX_BODY = 128 * 1024


class PanelError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def bad(message):
    raise PanelError(HTTP.BAD_REQUEST, message)


def text(value, field, limit=200):
    if not isinstance(value, str) or not value.strip() or len(value) > limit:
        bad(f"Заполните поле «{field}» (до {limit} символов)")
    return value.strip()


def day(value):
    if value in ("0", 0):
        return 0
    if not isinstance(value, str) or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", value):
        bad("Дата должна быть в формате ГГГГ-ММ-ДД или 0")
    try:
        until = dt.datetime.fromisoformat(value).replace(tzinfo=dt.timezone.utc)
        until += dt.timedelta(days=1)
    except (ValueError, OverflowError):
        bad("Некорректная дата")
    if until <= NOW():
        bad("Дата окончания уже прошла")
    return int(until.timestamp())


def encoded(value):
    return base64.urlsafe_b64encode(value.encode()).decode().rstrip("=")


def address(value):
    try:
        parsed = url.urlsplit("//" + value)
        if parsed.path or parsed.query or parsed.fragment or parsed.username or not parsed.port:
            raise ValueError()
        ipaddress.ip_address(parsed.hostname)
    except (ValueError, AttributeError):
        bad("Адрес Jorey должен быть IP:порт (IPv6 в квадратных скобках)")
    return value


def normalized_settings(protocol, data, old):
    if protocol not in PROTOCOLS:
        bad("Неизвестный протокол")
    clean = {}
    for key in FIELDS[protocol]:
        value = data.get(key, "")
        if key in SECRET_FIELDS and value == "" and key in old:
            value = old[key]
        if key == "hashes" or (key == "caPem" and protocol != "Jorey"):
            clean[key] = value.strip() if isinstance(value, str) else ""
        elif key == "providerData":
            if isinstance(value, str):
                try:
                    value = json.loads(value)
                except ValueError:
                    bad("providerData должен содержать JSON-объект")
            if not isinstance(value, dict):
                bad("providerData должен содержать JSON-объект")
            clean[key] = value
        else:
            clean[key] = text(value, key, 16384 if key == "caPem" else 512)
    if "url" in clean:
        try:
            target = url.urlsplit(clean["url"])
            if target.scheme not in ("http", "https") or not target.hostname or target.username or target.query or target.fragment:
                raise ValueError()
            _ = target.port
        except ValueError:
            bad("Укажите базовый адрес HTTP(S) API")
    if protocol in ("RoVS", "CSQTTR"):
        if not re.fullmatch(r"[a-zA-Z0-9.:-]+", clean["host"]):
            bad("Некорректный адрес сервера")
        if not clean["port"].isdigit() or not 1 <= int(clean["port"]) <= 65535:
            bad("Некорректный порт сервера")
    if protocol == "Jorey":
        for key in ("wss", "https"):
            address(clean[key])
        if "-----BEGIN CERTIFICATE-----" not in clean["caPem"]:
            bad("Укажите доверенный CA в формате PEM")
    return clean


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def upstream(settings, path, body=None, method="POST"):
    request = urllib.request.Request(
        settings["url"].rstrip("/") + path,
        data=json.dumps(body).encode() if body is not None else None,
        method=method,
        headers={"Authorization": "Bearer " + settings["token"], "Content-Type": "application/json"},
    )
    try:
        context = ssl.create_default_context(cadata=settings.get("caPem") or None)
        opener = urllib.request.build_opener(NoRedirect(), urllib.request.HTTPSHandler(context=context))
        with opener.open(request, timeout=100) as response:
            payload = response.read(MAX_BODY + 1)
        if not payload:
            return {}
        result = json.loads(payload)
        if not isinstance(result, dict) or result.get("ok") is False:
            raise ValueError()
        return result
    except (OSError, ValueError) as error:
        status = getattr(error, "code", None)
        message = f"Сервер выпуска отклонил запрос (HTTP {status})" if status else "Ошибка ответа сервера выпуска"
        raise PanelError(HTTP.BAD_GATEWAY, message) from error


def provision(protocol, settings, name, expires):
    if protocol == "ToTS":
        identity = str(uuid.uuid4())
        days = validity_days(expires)
        result = upstream(settings, "/v1/configs", {
            "device_id": identity, "password": secrets.token_hex(24),
            "provider": settings["provider"], "provider_data": settings["providerData"],
            "valid_days": days,
        })
        link = result.get("uri")
        if not isinstance(link, str) or not re.fullmatch(r"tots://[A-Za-z0-9_-]+={0,2}", link):
            with contextlib.suppress(PanelError):
                upstream(settings, "/v1/configs/" + identity, method="DELETE")
            raise PanelError(HTTP.BAD_GATEWAY, "ToTS не вернул конфиг")
        upstream_expiry = result.get("expires_at", "")
        if not expires:
            if not isinstance(upstream_expiry, str) or not upstream_expiry.startswith("9999-"):
                with contextlib.suppress(PanelError):
                    upstream(settings, "/v1/configs/" + identity, method="DELETE")
                raise PanelError(HTTP.BAD_GATEWAY, "Для бессрочных конфигов обновите сервер ToTS")
            upstream_expiry = ""
        return link, identity, upstream_expiry
    if protocol == "Jorey":
        result = upstream(settings, "/v1/clients", {"expiry": expires})
        identity, psk = result.get("client_id", ""), result.get("psk", "")
        if not (isinstance(identity, str) and re.fullmatch(r"[a-f0-9]{32}", identity)
                and isinstance(psk, str) and re.fullmatch(r"[a-f0-9]{64}", psk)):
            raise PanelError(HTTP.BAD_GATEWAY, "Jorey не вернул ключ клиента")
        config = {k: settings[k] for k in ("wss", "https", "tlsName", "caPem")}
        config.update(version=1, seed=secrets.token_urlsafe(24), clientId=identity, psk=psk)
        return "jorey://" + encoded(json.dumps(config, separators=(",", ":"))), identity, ""
    password = secrets.token_hex(24)
    result = upstream(settings, "/api/clients", {
        "name": name, "days": validity_days(expires), "password": password,
        "peer_port": int(settings["port"]), "hash": settings["hashes"],
    })
    if result.get("password") != password or result.get("reload_error"):
        with contextlib.suppress(PanelError):
            upstream(settings, "/api/clients/" + password, method="DELETE")
        raise PanelError(HTTP.BAD_GATEWAY, "Ядро не подтвердило добавление пароля")
    arguments = {
        "v": "2", "host": settings["host"], "peer": settings["port"],
        "password": password,
    }
    if settings["hashes"]:
        arguments["hashes"] = settings["hashes"]
    return protocol.lower() + "://connect?" + url.urlencode(arguments, safe="+,"), "", ""


def validity_days(expires):
    if not expires:
        return 0
    days = max(1, (expires - int(NOW().timestamp()) + 86399) // 86400)
    if days > 3650:
        bad("Срок действия не может превышать 3650 дней")
    return days


def connect(path):
    db = sqlite3.connect(path)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys=ON")
    return db


def initialize(path):
    with contextlib.closing(connect(path)) as db:
        db.executescript("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS groups (id TEXT PRIMARY KEY, name TEXT UNIQUE NOT NULL);
        CREATE TABLE IF NOT EXISTS settings (protocol TEXT PRIMARY KEY, data TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS configs (
          id TEXT PRIMARY KEY, name TEXT NOT NULL, protocol TEXT NOT NULL,
          group_id TEXT REFERENCES groups(id), expiry INTEGER NOT NULL,
          link TEXT NOT NULL, upstream_id TEXT NOT NULL, upstream_expiry TEXT NOT NULL,
          created INTEGER NOT NULL
        );
        """)


def setting(db, protocol):
    row = db.execute("SELECT data FROM settings WHERE protocol=?", (protocol,)).fetchone()
    return json.loads(row["data"]) if row else {}


def client_fields(db, body):
    name = text(body.get("name"), "Имя", 80)
    group = body.get("group_id") or None
    if group is not None and (not isinstance(group, str) or not db.execute("SELECT 1 FROM groups WHERE id=?", (group,)).fetchone()):
        bad("Группа не найдена")
    return name, group


def public_config(row):
    result = dict(row)
    result.pop("upstream_id")
    result["subscription"] = "/config/" + row["id"]
    result["import"] = "lalune://" + encoded(row["link"])
    return result


def page(title, content):
    return f"""<!doctype html><html lang="ru"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>{html.escape(title)} — LaLune</title>
    <style>
    *{{box-sizing:border-box}} body{{margin:0;background:#10172b;color:#edf0fb;font:16px system-ui,sans-serif}}
    main{{max-width:620px;margin:9vh auto;padding:24px}}
    article{{padding:clamp(16px,5vw,36px);background:#19243e;border:1px solid #364565;border-radius:20px}}
    h1{{margin-top:0}} p,label{{color:#bec9e5}} img{{display:block;width:min(100%,320px);margin:24px auto;border-radius:8px}}
    textarea{{display:block;width:100%;margin:12px 0 24px;padding:12px;background:#10172b;color:#edf0fb;border:1px solid #364565;border-radius:8px;resize:vertical}}
    a{{display:inline-block;background:#c1d0ff;color:#15234d;padding:12px 18px;border-radius:10px;font-weight:650;text-decoration:none}}
    </style></head><body><main><article>{content}</article></main></body></html>"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        # Paths include subscription bearer secrets.
        pass

    def send(self, status, data, content_type="application/json"):
        if content_type == "application/json":
            data = json.dumps(data, ensure_ascii=False).encode()
        elif isinstance(data, str):
            data = data.encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(data)

    def json_body(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= MAX_BODY:
                bad("Недопустимый размер запроса")
            data = json.loads(self.rfile.read(length))
        except (ValueError, UnicodeError):
            bad("Некорректный JSON")
        if not isinstance(data, dict):
            bad("Ожидается JSON-объект")
        return data

    def do_GET(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    def do_PUT(self):
        self.dispatch("PUT")

    def dispatch(self, method):
        path = url.urlsplit(self.path).path
        try:
            if path == "/health" and method == "GET":
                return self.send(HTTP.OK, {"status": "ok"})
            if path.startswith("/api/"):
                token = self.headers.get("Authorization", "").encode()
                if not hmac.compare_digest(token, self.server.authorization):
                    raise PanelError(HTTP.UNAUTHORIZED, "Введите токен панели")
                with contextlib.closing(connect(self.server.database)) as db, db:
                    status, payload = self.api(db, path, method)
                return self.send(status, payload)
            if path.startswith("/config/") and method == "GET":
                return self.subscription(path)
            if method == "GET":
                root = self.server.web
                file = (root / path.lstrip("/")).resolve() if path != "/" else root / "index.html"
                if file.is_relative_to(root) and file.is_file():
                    return self.send(HTTP.OK, file.read_bytes(), mimetypes.guess_type(file)[0] or "application/octet-stream")
            raise PanelError(HTTP.NOT_FOUND, "Страница не найдена")
        except PanelError as error:
            if path.startswith("/config/"):
                return self.send(error.status, page("Подписка", "<h1>" + html.escape(str(error)) + "</h1>"), "text/html; charset=utf-8")
            return self.send(error.status, {"error": str(error)})
        except sqlite3.IntegrityError:
            return self.send(HTTP.CONFLICT, {"error": "Группа уже существует или была удалена"})
        except (BrokenPipeError, ConnectionResetError):
            return
        except Exception as error:
            print("Panel request failed:", type(error).__name__, flush=True)
            return self.send(HTTP.INTERNAL_SERVER_ERROR, {"error": "Внутренняя ошибка панели"})

    def api(self, db, path, method):
        if path == "/api/configs" and method == "GET":
            rows = db.execute("SELECT * FROM configs ORDER BY created DESC, id").fetchall()
            return HTTP.OK, {"configs": [public_config(row) for row in rows]}
        if path == "/api/groups" and method == "GET":
            rows = db.execute("SELECT * FROM groups ORDER BY name").fetchall()
            return HTTP.OK, {"groups": [dict(row) for row in rows]}
        if path == "/api/groups" and method == "POST":
            name = text(self.json_body().get("name"), "Имя группы", 80)
            identity = uuid.uuid4().hex
            db.execute("INSERT INTO groups VALUES (?,?)", (identity, name))
            return HTTP.CREATED, {"id": identity, "name": name}
        if path == "/api/settings" and method == "GET":
            return HTTP.OK, {
                protocol: {k: ("" if k in SECRET_FIELDS else v) for k, v in setting(db, protocol).items()}
                for protocol in PROTOCOLS
            }
        if path.startswith("/api/settings/") and method == "PUT":
            protocol = path.rsplit("/", 1)[-1]
            clean = normalized_settings(protocol, self.json_body(), setting(db, protocol))
            db.execute("INSERT OR REPLACE INTO settings VALUES (?,?)", (protocol, json.dumps(clean)))
            return HTTP.OK, {"status": "saved"}
        if method == "PUT" and re.fullmatch(r"/api/configs/[A-Za-z0-9_-]{32}", path):
            identity = path.rsplit("/", 1)[-1]
            body = self.json_body()
            name, group = client_fields(db, body)
            if db.execute("UPDATE configs SET name=?, group_id=? WHERE id=?", (name, group, identity)).rowcount == 0:
                raise PanelError(HTTP.NOT_FOUND, "Клиент не найден")
            return HTTP.OK, public_config(db.execute("SELECT * FROM configs WHERE id=?", (identity,)).fetchone())
        if path == "/api/configs" and method == "POST":
            body = self.json_body()
            name, group = client_fields(db, body)
            protocol = body.get("protocol")
            if protocol not in PROTOCOLS:
                bad("Выберите протокол")
            expiry = day(body.get("expiry"))
            settings = setting(db, protocol)
            if not settings:
                raise PanelError(HTTP.CONFLICT, "Сначала настройте сервер этого протокола")
            identity = secrets.token_urlsafe(24)
            link, upstream_id, upstream_expiry = provision(protocol, settings, name, expiry)
            db.execute("INSERT INTO configs VALUES (?,?,?,?,?,?,?,?,?)", (
                identity, name, protocol, group, expiry, link, upstream_id, upstream_expiry, int(NOW().timestamp())
            ))
            return HTTP.CREATED, public_config(db.execute("SELECT * FROM configs WHERE id=?", (identity,)).fetchone())
        raise PanelError(HTTP.NOT_FOUND, "Метод API не найден")

    def subscription(self, path):
        match = re.fullmatch(r"/config/([A-Za-z0-9_-]{32})(/qr\.svg)?", path)
        if not match:
            raise PanelError(HTTP.NOT_FOUND, "Подписка не найдена")
        identity, qr = match.groups()
        with contextlib.closing(connect(self.server.database)) as db:
            row = db.execute("SELECT * FROM configs WHERE id=?", (identity,)).fetchone()
        if row is None:
            raise PanelError(HTTP.NOT_FOUND, "Подписка не найдена")
        expiry = row["expiry"]
        source_expiry = row["upstream_expiry"]
        if (expiry and expiry <= NOW().timestamp()) or (
            source_expiry and dt.datetime.fromisoformat(source_expiry.replace("Z", "+00:00")) <= NOW()
        ):
            raise PanelError(HTTP.GONE, "Срок действия конфигурации истёк")
        data = public_config(row)
        if qr:
            import qrcode
            from qrcode.image.svg import SvgPathFillImage
            result = qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_L, box_size=8)
            result.add_data(data["link"])
            try:
                result.make(fit=True)
            except qrcode.exceptions.DataOverflowError:
                result.clear()
                origin = self.server.public_url
                if not origin:
                    raise PanelError(HTTP.UNPROCESSABLE_ENTITY, "Конфиг слишком большой для QR")
                result.add_data(origin + data["subscription"])
                result.make(fit=True)
            image = result.make_image(image_factory=SvgPathFillImage)
            out = io.BytesIO()
            image.save(out)
            return self.send(HTTP.OK, out.getvalue(), "image/svg+xml")
        title, protocol, link, deep = (html.escape(value, quote=True) for value in (data["name"], data["protocol"], data["link"], data["import"]))
        expiration = (dt.datetime.fromtimestamp(expiry - 1, dt.timezone.utc).strftime("%d.%m.%Y") if expiry else "бессрочно")
        return self.send(HTTP.OK, page(data["name"], f"""
        <h1>{title}</h1><p>{protocol} · {expiration}</p>
        <img src="{data["subscription"]}/qr.svg" alt="QR-код подключения" style="background:white">
        <label for="profile">Конфиг для подключения</label>
        <textarea id="profile" readonly rows="4" spellcheck="false">{link}</textarea>
        <a href="{deep}">Импортировать в LaLune</a>
        """), "text/html; charset=utf-8")


def create_server(address, database, web, token, public_url=""):
    initialize(database)
    server = ThreadingHTTPServer(address, Handler)
    server.authorization = ("Bearer " + token).encode()
    server.database = database
    server.web = Path(web).resolve()
    server.public_url = public_url.rstrip("/")
    return server


if __name__ == "__main__":
    os.umask(0o077)
    token = os.environ.get("PANEL_TOKEN", "")
    if len(token) < 24:
        raise SystemExit("PANEL_TOKEN must be at least 24 characters")
    create_server(("0.0.0.0", 8080), os.environ.get("PANEL_DATABASE", "/data/panel.sqlite3"),
                  os.environ.get("PANEL_WEB", "/app/web"), token, os.environ.get("PANEL_PUBLIC_URL", "")).serve_forever()
