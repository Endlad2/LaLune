# SPDX-License-Identifier: Apache-2.0
"""VK login helpers for the LaLune Auth site.

The primary flow is the VK OAuth password grant, which returns a messages
token together with image captcha / 2FA challenges. VK may block password
grant attempts from a datacenter address (flood control); the site then offers
VK's own OAuth page, whose token is captured by the app's WebView.
"""

from __future__ import annotations

import requests

VK_CLIENT_ID = "2274003"
VK_CLIENT_SECRET = "hHbZxrka2uZ6jB1inYsH"
VK_OAUTH_CLIENT_ID = "6287487"
VK_TOKEN_ENDPOINT = "https://oauth.vk.com/token"
VK_AUTHORIZE_URL = (
    "https://oauth.vk.com/authorize"
    "?client_id=6287487&display=page"
    "&redirect_uri=https%3A%2F%2Foauth.vk.com%2Fblank.html"
    "&response_type=token&scope=messages&v=5.199"
)
VK_USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/144.0.0.0 Safari/537.36"
)


class VkAuthError(Exception):
    pass


def _payload(login: str, password: str, captcha_sid: str = "", captcha_key: str = "",
             code: str = "", validation_sid: str = "") -> dict:
    data = {
        "grant_type": "password",
        "client_id": VK_CLIENT_ID,
        "client_secret": VK_CLIENT_SECRET,
        "username": login.strip(),
        "password": password,
        "scope": "messages",
        "v": "5.199",
        "2fa_supported": "1",
        "lang": "ru",
    }
    if captcha_sid:
        data["captcha_sid"] = captcha_sid
        data["captcha_key"] = captcha_key
    if code:
        data["code"] = code
    if validation_sid:
        data["validation_sid"] = validation_sid
    return data


def login(
    http: requests.Session,
    login: str,
    password: str,
    captcha_sid: str = "",
    captcha_key: str = "",
    code: str = "",
    validation_sid: str = "",
) -> dict:
    """Returns one of:
    {"token": str, "user": str, "expires": int|None}
    {"captcha": {sid, image_url, image_bytes}}
    {"validation": {type, sid, description}}
    {"error": str, "fallback": bool}
    """
    if not login.strip() or not password:
        return {"error": "Введите телефон/email и пароль"}
    try:
        response = http.post(
            VK_TOKEN_ENDPOINT,
            data=_payload(
                login, password, captcha_sid, captcha_key, code, validation_sid
            ),
            timeout=25,
            headers={"User-Agent": VK_USER_AGENT},
        )
    except requests.RequestException:
        return {"error": "Не удалось связаться с VK. Проверьте соединение."}
    try:
        data = response.json()
    except ValueError:
        return {"error": "VK вернул неожиданный ответ"}

    if isinstance(data, dict) and data.get("access_token"):
        expires_in = data.get("expires_in")
        try:
            expires_in = int(expires_in) if expires_in is not None else 0
        except (TypeError, ValueError):
            expires_in = 0
        expires = int(__import__("time").time()) + expires_in if expires_in > 0 else None
        return {
            "token": str(data["access_token"]),
            "user": str(data.get("user_id", "")),
            "expires": expires,
        }

    error = str(data.get("error", "")) if isinstance(data, dict) else ""
    description = str(data.get("error_description", "")) if isinstance(data, dict) else ""
    lowered = (error + " " + description).lower()

    if (
        error == "need_captcha"
        or "captcha" in error
        or (isinstance(data, dict) and bool(data.get("captcha_sid")))
        or (isinstance(data, dict) and bool(data.get("captcha_img")))
    ):
        sid = str(data.get("captcha_sid", "") or captcha_sid)
        image_url = str(data.get("captcha_img", ""))
        image_bytes = None
        image_type = "image/jpeg"
        if image_url:
            try:
                image = http.get(
                    image_url, timeout=15, headers={"User-Agent": VK_USER_AGENT}
                )
                if image.status_code == 200 and image.content:
                    image_bytes = image.content
                    image_type = image.headers.get("Content-Type", image_type)
            except requests.RequestException:
                image_bytes = None
        if sid and image_bytes:
            return {
                "captcha": {
                    "sid": sid,
                    "image_url": image_url,
                    "image_bytes": image_bytes,
                    "image_type": image_type,
                }
            }
        return {
            "error": "VK требует капчу. Попробуйте войти через страницу VK.",
            "fallback": True,
        }

    if (
        "need_validation" in lowered
        or "validation" in error.lower()
        or "2fa" in lowered
    ):
        validation = {
            "type": str(data.get("validation_type", "2fa")),
            "sid": str(data.get("validation_sid", "")),
            "description": description,
            "attempts": data.get("validation_attempts"),
        }
        return {"validation": validation}

    if (
        "flood" in lowered
        or "bruteforce" in lowered
        or "too many" in lowered
        or error == "9;Flood control"
    ):
        return {
            "error": "VK временно ограничил вход по паролю с этого сервера. "
            "Войдите через страницу VK.",
            "fallback": True,
        }

    if error in ("invalid_client", "invalid_request"):
        return {
            "error": "VK отклонил вход приложения. Попробуйте войти через страницу VK.",
            "fallback": True,
        }

    if "invalid" in lowered or "wrong" in lowered or "incorrect" in lowered:
        return {"error": "Неверный логин или пароль"}

    fallback_message = "Не удалось войти в VK"
    if description:
        fallback_message = f"{fallback_message}: {description}"
    return {"error": fallback_message, "fallback": bool(error)}


def build_profile(token: str, user: str = "", expires: int | None = None) -> dict:
    entry = {"token": token}
    if user:
        entry["user"] = user
    if expires:
        entry["expires"] = expires
    return {"rawline_accounts": 1, "vk": [entry]}
