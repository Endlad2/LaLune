#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""LaLune Auth — a small HTTPS site that turns a MAX or VK login into a
Rawline-compatible account profile and posts it to the LaLune iOS WebView.

The site is reachable only through the LaLune Soar profile (the Soar server
relays port 8446 and blocks every other destination).
"""

from __future__ import annotations

import html
import json
import os
import secrets
import ssl
import threading
import time
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import requests

import max_auth
import vk_auth

HOST = "0.0.0.0"
PORT = int(os.environ.get("LALUNE_AUTH_PORT", "8446"))
CERT = os.environ.get("LALUNE_AUTH_CERT", "/etc/swg-panel/tls/fullchain.pem")
KEY = os.environ.get("LALUNE_AUTH_KEY", "/etc/swg-panel/tls/key.pem")
COOKIE_NAME = "lalune_auth_sid"
SESSION_TTL = 30 * 60
MAX_BODY = 64 * 1024
SCRIPT_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "lalune_account.js")

sessions: dict[str, dict] = {}
sessions_lock = threading.Lock()


def _prune_sessions() -> None:
    now = time.time()
    expired: list[dict] = []
    with sessions_lock:
        for sid in list(sessions):
            session = sessions[sid]
            if now - session.get("created", now) > SESSION_TTL:
                expired.append(session)
                sessions.pop(sid, None)
    for session in expired:
        max_session = session.get("max")
        if max_session is not None:
            try:
                max_session.close()
            except Exception:
                pass


def _esc(value: object) -> str:
    return html.escape(str(value), quote=True)


def _page(title: str, body: str, *, back: bool = True) -> str:
    back_link = '<a class="back" href="/">← Назад</a>' if back else ""
    return f"""<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>{_esc(title)} · LaLune Auth</title>
<style>
  :root {{ color-scheme: dark; }}
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0; min-height: 100vh; padding: 22px 16px 32px;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif;
    color: #f2f6f3;
    background:
      radial-gradient(1200px 600px at 15% -10%, rgba(47,191,113,.28), transparent 60%),
      radial-gradient(900px 600px at 110% 10%, rgba(93,143,255,.24), transparent 55%),
      linear-gradient(160deg, #0b1310, #101b16 55%, #0b1016);
  }}
  .wrap {{ max-width: 430px; margin: 0 auto; }}
  .back {{ color: rgba(255,255,255,.62); text-decoration: none; font-size: 13px; }}
  h1 {{ font-size: 26px; margin: 22px 0 6px; letter-spacing: -.02em; }}
  .lead {{ color: rgba(255,255,255,.72); line-height: 1.45; font-size: 14px; margin: 0 0 18px; }}
  .card {{
    background: rgba(255,255,255,.075); border: 1px solid rgba(255,255,255,.16);
    border-radius: 20px; padding: 18px; margin: 14px 0;
    backdrop-filter: blur(18px); -webkit-backdrop-filter: blur(18px);
  }}
  label {{ display: block; font-size: 12px; color: rgba(255,255,255,.68); margin: 0 0 6px; }}
  input {{
    width: 100%; padding: 13px 14px; border-radius: 12px; border: 1px solid rgba(255,255,255,.18);
    background: rgba(0,0,0,.28); color: #fff; font-size: 16px; outline: none; margin-bottom: 12px;
  }}
  input:focus {{ border-color: rgba(124,255,154,.65); }}
  button, .btn {{
    display: block; width: 100%; padding: 14px 16px; border-radius: 13px; border: 0;
    background: linear-gradient(135deg, #2fbf71, #7cff9a); color: #05210f;
    font-size: 15px; font-weight: 700; text-align: center; text-decoration: none;
    cursor: pointer; margin-top: 4px;
  }}
  .btn.secondary {{ background: rgba(255,255,255,.09); color: #fff; border: 1px solid rgba(255,255,255,.18); }}
  .btn.link {{ background: transparent; color: #9fd8ff; border: 0; padding: 8px; font-size: 13px; font-weight: 600; }}
  .error {{ background: rgba(229,72,77,.16); border: 1px solid rgba(229,72,77,.45); border-radius: 12px; padding: 11px 13px; font-size: 13px; line-height: 1.4; margin-bottom: 12px; }}
  .ok {{ background: rgba(47,191,113,.16); border: 1px solid rgba(47,191,113,.45); border-radius: 14px; padding: 14px; font-size: 14px; line-height: 1.45; }}
  .muted {{ color: rgba(255,255,255,.55); font-size: 12px; line-height: 1.4; }}
  .captcha {{ display: block; border-radius: 12px; margin: 8px 0 12px; width: 100%; max-height: 140px; object-fit: contain; background: #fff; }}
  a {{ color: #9fd8ff; }}
</style>
</head>
<body><div class="wrap">{back_link}{body}</div></body>
</html>"""


def _error_block(message: str) -> str:
    return f'<div class="error">{_esc(message)}</div>' if message else ""


def _home_page() -> str:
    body = """
<h1>LaLune Auth</h1>
<p class="lead">Войдите в аккаунт, чтобы привязать его к LaLune. Вход выполняет сервер LaLune, а готовую привязку получает приложение на этом устройстве.</p>
<a class="btn" href="/max/">Вход в MAX</a>
<div style="height:10px"></div>
<a class="btn secondary" href="/vk/">Вход в ВК</a>
<div class="card" style="margin-top:20px">
<p class="muted" style="margin:0">Сайт работает только через временный профиль Soar LaLune. Пароль не сохраняется и не передаётся никуда, кроме входа в сервис.</p>
</div>
"""
    return _page("LaLune Auth", body, back=False)


def _max_start_page(error: str = "") -> str:
    body = f"""
<h1>Вход в MAX</h1>
<p class="lead">Введите номер телефона аккаунта MAX. MAX отправит код подтверждения в приложение или сообщением.</p>
{_error_block(error)}
<div class="card">
<form method="post" action="/max/start">
  <label for="phone">Номер телефона</label>
  <input id="phone" name="phone" type="tel" inputmode="tel" autocomplete="tel" placeholder="+7 999 000-00-00" required>
  <button type="submit">Получить код</button>
</form>
</div>
<p class="muted">Для входа нужен существующий аккаунт MAX. Новые аккаунты зарегистрируйте в приложении MAX.</p>
"""
    return _page("Вход в MAX", body)


def _max_code_page(phone: str, error: str = "", message: str = "") -> str:
    body = f"""
<h1>Код из MAX</h1>
<p class="lead">Мы запросили код для номера <strong>{_esc(phone)}</strong>. Он придёт в приложение MAX или по SMS.</p>
{_error_block(error)}
{_error_block(message) if message else ''}
<div class="card">
<form method="post" action="/max/verify">
  <label for="code">Код подтверждения</label>
  <input id="code" name="code" type="text" inputmode="numeric" autocomplete="one-time-code" placeholder="123456" required>
  <button type="submit">Подтвердить</button>
</form>
</div>
<form method="post" action="/max/resend">
  <button class="btn link" type="submit">Отправить код ещё раз</button>
</form>
"""
    return _page("Код из MAX", body)


def _max_password_page(hint: str = "", error: str = "") -> str:
    hint_block = f'<p class="muted">Подсказка: {_esc(hint)}</p>' if hint else ""
    body = f"""
<h1>Пароль MAX</h1>
<p class="lead">В аккаунте включена двухфакторная аутентификация. Введите пароль MAX.</p>
{_error_block(error)}
{hint_block}
<div class="card">
<form method="post" action="/max/password">
  <label for="password">Пароль</label>
  <input id="password" name="password" type="password" autocomplete="current-password" required>
  <button type="submit">Войти</button>
</form>
</div>
"""
    return _page("Пароль MAX", body)


def _max_group_page(error: str = "", group: str = "") -> str:
    body = f"""
<h1>Группа для звонков</h1>
<p class="lead">Вход в MAX выполнен. Укажите группу, в которой будут проходить звонки. Номер группы виден в адресе чата: <span class="muted">https://web.max.ru/-123456789</span>.</p>
{_error_block(error)}
<div class="card">
<form method="post" action="/max/group">
  <label for="group">Ссылка на группу или её номер</label>
  <input id="group" name="group" type="text" value="{_esc(group)}" placeholder="-123456789" required>
  <button type="submit">Привязать MAX</button>
</form>
</div>
"""
    return _page("Группа MAX", body)


def _vk_start_page(error: str = "", login: str = "", *, fallback: bool = False) -> str:
    fallback_block = ""
    if fallback:
        fallback_block = """
<div class="card" style="margin-top:4px">
<p class="lead" style="margin:0 0 10px">Если VK не пускает по паролю с сервера, войдите на официальной странице VK — после входа привязка импортируется в LaLune автоматически.</p>
<a class="btn secondary" href="/vk/oauth">Войти через страницу VK</a>
</div>
"""
    body = f"""
<h1>Вход в ВК</h1>
<p class="lead">Введите телефон или email и пароль аккаунта ВКонтакте. Пароль обрабатывается на сервере LaLune только для получения токена.</p>
{_error_block(error)}
<div class="card">
<form method="post" action="/vk/login">
  <label for="login">Телефон или email</label>
  <input id="login" name="login" type="text" autocomplete="username" value="{_esc(login)}" placeholder="+7 999 000-00-00" required>
  <label for="password">Пароль</label>
  <input id="password" name="password" type="password" autocomplete="current-password" required>
  <button type="submit">Войти</button>
</form>
</div>
{fallback_block}
"""
    return _page("Вход в ВК", body)


def _vk_captcha_page(sid: str, sid_token: int, error: str = "") -> str:
    body = f"""
<h1>Проверка VK</h1>
<p class="lead">VK попросил подтвердить, что вы не робот. Введите символы с картинки.</p>
{_error_block(error)}
<div class="card">
<img class="captcha" src="/vk/captcha?t={sid_token}" alt="Капча VK">
<form method="post" action="/vk/captcha">
  <label for="captcha_key">Символы с картинки</label>
  <input id="captcha_key" name="captcha_key" type="text" autocomplete="off" autocapitalize="none" required>
  <button type="submit">Продолжить</button>
</form>
</div>
"""
    return _page("Проверка VK", body)


def _vk_2fa_page(error: str = "") -> str:
    body = f"""
<h1>Подтверждение входа</h1>
<p class="lead">VK запросил дополнительное подтверждение. Введите код из SMS или приложения-аутентификатора.</p>
{_error_block(error)}
<div class="card">
<form method="post" action="/vk/2fa">
  <label for="code">Код подтверждения</label>
  <input id="code" name="code" type="text" inputmode="numeric" autocomplete="one-time-code" placeholder="123456" required>
  <button type="submit">Подтвердить</button>
</form>
</div>
"""
    return _page("Подтверждение VK", body)


def _done_page(profile: dict) -> str:
    profile_json = json.dumps(profile, ensure_ascii=False, separators=(",", ":"))
    body = f"""
<div class="card" style="margin-top:48px;text-align:center">
  <div class="ok">Готово! Привязки переданы в LaLune. Окно сейчас закроется.</div>
</div>
<script>
(function () {{
  var profile = {json.dumps(profile_json)};
  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.laluneAuth) {{
    window.webkit.messageHandlers.laluneAuth.postMessage(profile);
  }} else {{
    window.location.href = 'lalune://bindings?data=' + encodeURIComponent(profile);
  }}
}})();
</script>
"""
    return _page("Готово", body, back=False)


class Handler(BaseHTTPRequestHandler):
    server_version = "LaLuneAuth/1.0"

    def log_message(self, format: str, *args) -> None:  # noqa: A003
        # Keep account-related paths out of the access log query strings.
        print("%s - %s" % (self.address_string(), format % args), flush=True)

    # ------------------------------------------------------------------ util
    def _session(self) -> tuple[str, dict]:
        cookie = SimpleCookie(self.headers.get("Cookie", ""))
        morsel = cookie.get(COOKIE_NAME)
        if morsel and morsel.value in sessions:
            return morsel.value, sessions[morsel.value]
        sid = secrets.token_urlsafe(24)
        session = {
            "created": time.time(),
            "http": requests.Session(),
        }
        with sessions_lock:
            sessions[sid] = session
        self._new_sid = sid
        return sid, session

    def _send(self, status: int, body: bytes, content_type: str,
              extra_headers: dict[str, str] | None = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        if getattr(self, "_new_sid", None):
            self.send_header(
                "Set-Cookie",
                f"{COOKIE_NAME}={self._new_sid}; Path=/; Secure; HttpOnly; SameSite=Lax",
            )
            self._new_sid = None
        for name, value in (extra_headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _html(self, page: str, status: int = 200) -> None:
        self._send(status, page.encode("utf-8"), "text/html; charset=utf-8")

    def _redirect(self, location: str) -> None:
        self._send(303, b"", "text/plain; charset=utf-8", {"Location": location})

    def _form(self) -> dict[str, str]:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0 or length > MAX_BODY:
            return {}
        body = self.rfile.read(length).decode("utf-8", "replace")
        parsed = parse_qs(body, keep_blank_values=True)
        return {key: values[0] for key, values in parsed.items() if values}

    def _close_max(self, session: dict) -> None:
        max_session = session.pop("max", None)
        if max_session is not None:
            try:
                max_session.close()
            except Exception:
                pass

    @staticmethod
    def _clear_secrets(session: dict) -> None:
        for key in ("vk_pending",):
            session.pop(key, None)

    # ------------------------------------------------------------------ GET
    def do_GET(self) -> None:
        _prune_sessions()
        path = urlparse(self.path).path
        _sid, session = self._session()
        if path == "/":
            self._html(_home_page())
        elif path in ("/max", "/max/"):
            self._html(_max_start_page())
        elif path in ("/max/code", "/max/code/"):
            max_session = session.get("max")
            if max_session is None:
                self._redirect("/max/")
                return
            self._html(_max_code_page(max_session.phone, message=self._query("m")))
        elif path in ("/max/password", "/max/password/"):
            max_session = session.get("max")
            if max_session is None or not max_session.track_id:
                self._redirect("/max/")
                return
            self._html(_max_password_page())
        elif path in ("/max/group", "/max/group/"):
            if not session.get("max_token"):
                self._redirect("/max/")
                return
            self._html(_max_group_page())
        elif path in ("/vk", "/vk/"):
            self._html(_vk_start_page())
        elif path in ("/vk/oauth", "/vk/oauth/"):
            self._redirect(vk_auth.VK_AUTHORIZE_URL)
        elif path == "/vk/captcha":
            pending = session.get("vk_pending") or {}
            token = self._query("t")
            if not pending.get("captcha") or token != str(pending.get("captcha_token")):
                self._send(404, b"", "text/plain")
                return
            self._send(
                200,
                pending["captcha"],
                pending.get("captcha_type", "image/jpeg"),
            )
        elif path in ("/vk/captcha_form", "/vk/captcha_form/"):
            pending = session.get("vk_pending") or {}
            if not pending.get("captcha"):
                self._redirect("/vk/")
                return
            self._html(
                _vk_captcha_page(
                    pending.get("login", ""),
                    pending.get("captcha_token", 0),
                )
            )
        elif path in ("/vk/2fa", "/vk/2fa/"):
            pending = session.get("vk_pending") or {}
            if not pending.get("validation"):
                self._redirect("/vk/")
                return
            self._html(_vk_2fa_page())
        elif path == "/health":
            self._send(200, b"ok", "text/plain; charset=utf-8")
        elif path in ("/safari/lalune_account.js", "/safari/"):
            try:
                with open(SCRIPT_PATH, "rb") as script_file:
                    script = script_file.read(MAX_BODY + 1)
            except OSError:
                self._send(404, b"", "text/plain; charset=utf-8")
                return
            if len(script) > MAX_BODY:
                self._send(500, b"", "text/plain; charset=utf-8")
                return
            self._send(200, script, "application/javascript; charset=utf-8")
        else:
            self._html(
                _page("Не найдено", '<h1>Страница не найдена</h1><p class="lead">Вернитесь на главную.</p>'),
                status=404,
            )

    def _query(self, name: str) -> str:
        return parse_qs(urlparse(self.path).query).get(name, [""])[0]

    # ------------------------------------------------------------------ POST
    def do_POST(self) -> None:
        _prune_sessions()
        path = urlparse(self.path).path
        form = self._form()
        _sid, session = self._session()
        if path == "/max/start":
            self._max_start(session, form)
        elif path == "/max/resend":
            self._max_resend(session)
        elif path == "/max/verify":
            self._max_verify(session, form)
        elif path == "/max/password":
            self._max_password(session, form)
        elif path == "/max/group":
            self._max_group(session, form)
        elif path == "/vk/login":
            self._vk_login(session, form)
        elif path == "/vk/captcha":
            self._vk_captcha(session, form)
        elif path == "/vk/2fa":
            self._vk_2fa(session, form)
        else:
            self._html(_page("Ошибка", '<h1>Неизвестное действие</h1>'), status=404)

    def _max_start(self, session: dict, form: dict) -> None:
        self._close_max(session)
        phone = form.get("phone", "")
        try:
            max_session = max_auth.MaxAuthSession.start(phone)
        except max_auth.MaxAuthError as error:
            self._html(_max_start_page(str(error)))
            return
        except Exception:
            self._html(_max_start_page("Не удалось запросить код MAX. Попробуйте ещё раз."))
            return
        session["max"] = max_session
        self._redirect("/max/code")

    def _max_resend(self, session: dict) -> None:
        max_session = session.get("max")
        if max_session is None:
            self._redirect("/max/")
            return
        try:
            max_session.resend()
        except max_auth.MaxAuthError as error:
            self._html(_max_code_page(max_session.phone, error=str(error)))
            return
        self._redirect("/max/code?m=Код отправлен ещё раз")

    def _max_verify(self, session: dict, form: dict) -> None:
        max_session = session.get("max")
        if max_session is None:
            self._redirect("/max/")
            return
        try:
            result = max_session.verify_code(form.get("code", ""))
        except max_auth.MaxAuthError as error:
            self._html(_max_code_page(max_session.phone, error=str(error)))
            return
        if result.get("password"):
            self._html(_max_password_page(result.get("hint", "")))
            return
        self._max_finish(session, max_session)

    def _max_password(self, session: dict, form: dict) -> None:
        max_session = session.get("max")
        if max_session is None or not max_session.track_id:
            self._redirect("/max/")
            return
        try:
            max_session.check_password(form.get("password", ""))
        except max_auth.MaxAuthError as error:
            self._html(_max_password_page(error=str(error)))
            return
        self._max_finish(session, max_session)

    def _max_finish(self, session: dict, max_session: "max_auth.MaxAuthSession") -> None:
        """Completes native LOGIN on the auth connection and stores the token."""
        try:
            token = max_session.login()
        except max_auth.MaxAuthError as error:
            self._html(
                _max_password_page(error=str(error))
                if max_session.track_id
                else _max_code_page(max_session.phone, error=str(error))
            )
            return
        # The binding is usable once LOGIN succeeded. Fetch one call token now
        # so a broken call path is reported on the site instead of silently
        # producing an unusable tunnel later.
        try:
            max_session.call_token()
        except Exception as error:  # noqa: BLE001 - diagnostics only
            print(f"MAX call token check failed: {error}", flush=True)
        device_id = max_session.device_id
        try:
            max_session.close()
        except Exception:
            pass
        session.pop("max", None)
        session["max_token"] = token
        session["max_device_id"] = device_id
        self._redirect("/max/group")

    def _max_group(self, session: dict, form: dict) -> None:
        token = session.get("max_token")
        if not token:
            self._redirect("/max/")
            return
        try:
            group = max_auth.normalize_group(form.get("group", ""))
        except max_auth.MaxAuthError as error:
            self._html(_max_group_page(error=str(error), group=form.get("group", "")))
            return
        profile = max_auth.build_profile(
            token, group, session.get("max_device_id", "")
        )
        session.pop("max_token", None)
        session.pop("max_device_id", None)
        self._clear_secrets(session)
        self._html(_done_page(profile))

    # ------------------------------------------------------------------ VK
    def _vk_login(self, session: dict, form: dict) -> None:
        login = form.get("login", "").strip()
        password = form.get("password", "")
        pending = {
            "login": login,
            "password": password,
        }
        result = vk_auth.login(session["http"], login, password)
        self._vk_result(session, pending, result, login)

    def _vk_captcha(self, session: dict, form: dict) -> None:
        pending = session.get("vk_pending") or {}
        if not pending.get("captcha"):
            self._redirect("/vk/")
            return
        result = vk_auth.login(
            session["http"],
            pending["login"],
            pending["password"],
            captcha_sid=pending.get("captcha_sid", ""),
            captcha_key=form.get("captcha_key", ""),
        )
        self._vk_result(session, pending, result, pending["login"])

    def _vk_2fa(self, session: dict, form: dict) -> None:
        pending = session.get("vk_pending") or {}
        if not pending.get("validation"):
            self._redirect("/vk/")
            return
        result = vk_auth.login(
            session["http"],
            pending["login"],
            pending["password"],
            code=form.get("code", ""),
            validation_sid=pending.get("validation", {}).get("sid", ""),
        )
        self._vk_result(session, pending, result, pending["login"])

    def _vk_result(self, session: dict, pending: dict, result: dict, login: str) -> None:
        if "token" in result:
            profile = vk_auth.build_profile(
                result["token"], result.get("user", ""), result.get("expires")
            )
            self._clear_secrets(session)
            self._html(_done_page(profile))
            return
        if "captcha" in result:
            captcha = result["captcha"]
            pending = {
                "login": pending["login"],
                "password": pending["password"],
                "captcha": captcha["image_bytes"],
                "captcha_type": captcha.get("image_type", "image/jpeg"),
                "captcha_sid": captcha["sid"],
                "captcha_token": secrets.randbelow(1_000_000_000),
            }
            session["vk_pending"] = pending
            self._redirect("/vk/captcha_form")
            return
        if "validation" in result:
            pending = {
                "login": pending["login"],
                "password": pending["password"],
                "validation": result["validation"],
            }
            session["vk_pending"] = pending
            self._redirect("/vk/2fa")
            return
        error = result.get("error", "Не удалось войти в VK")
        fallback = bool(result.get("fallback"))
        session.pop("vk_pending", None)
        self._html(_vk_start_page(error=error, login=login, fallback=fallback))


class TlsHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main() -> None:
    server = TlsHTTPServer((HOST, PORT), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(CERT, KEY)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    print(f"LaLune Auth listening on {HOST}:{PORT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
