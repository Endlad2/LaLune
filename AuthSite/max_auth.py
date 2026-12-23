# SPDX-License-Identifier: Apache-2.0
"""MAX (oneme) auth client used by the LaLune Auth site.

The phone login follows Komet's native protocol on `api2.oneme.ru:443`:

* raw TLS, 10-byte frame header (version 10, command, seq, opcode, packed len);
* outgoing payloads >= 32 bytes are LZ4-block compressed (flag in header);
* handshake 6 (INIT) returns `callsSeed`; AUTH_REQUEST 17 carries a 96-byte
  anti-spoof `mode` fingerprint derived from it;
* AUTH 18 verifies the code, 2FA uses AUTH_LOGIN_CHECK_PASSWORD 115;
* LOGIN 19 uses the native payload (`exp`, `chatCacheFingerprint`, sync flags)
  and OK_TOKEN 158 supplies the call token for TURN.

A keepalive thread sends PING 1 every 10 seconds while the user reads the SMS.
"""

from __future__ import annotations

import hashlib
import os
import secrets
import socket
import ssl
import struct
import threading
import time
import uuid
from dataclasses import dataclass

import lz4.block
import msgpack

MAX_NATIVE_HOST = "api2.oneme.ru"
MAX_NATIVE_PORT = 443
MAX_CA_PATH = os.environ.get(
    "LALUNE_AUTH_MAX_CA",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "oneme_ca.pem"),
)
MAX_USER_AGENT_HEADER = (
    "OKMessages/26.23.2 (Android 14; Xiaomi 23127PN0CG; 420dpi 420dpi 1080x2340)"
)

# Komet's current anti-spoof digests (app 26.23.2 / build 6779).
_SIGNATURE_DIGEST = bytes.fromhex(
    "1684414033eb263e2c615f8b7df5ed8793850a07656304997fbf07e9e21e1e93"
)
_DEX_DIGEST = bytes.fromhex(
    "38cff46f392dc1734c308be011c2f0d8da152a390b41063dbb2c913e3032f4b3"
)
_SO_DIGEST = bytes.fromhex(
    "634ecc42b246784d975f180b4fecf903df235cdf0476da47163a85630eb1a6a8"
)

MAX_NATIVE_AGENT = {
    "deviceType": "ANDROID",
    "appVersion": "26.23.2",
    "osVersion": "Android 14",
    "timezone": "Europe/Moscow",
    "screen": "420dpi 420dpi 1080x2340",
    "pushDeviceType": "GCM",
    "arch": "arm64-v8a",
    "locale": "ru",
    "buildNumber": 6779,
    "deviceName": "Xiaomi 23127PN0CG",
    "deviceLocale": "ru",
}

# Rawline's account profile stores user_agent as [String: String].
MAX_BINDING_AGENT = {
    "deviceType": "ANDROID",
    "appVersion": "26.23.2",
    "osVersion": "Android 14",
    "timezone": "Europe/Moscow",
    "screen": "420dpi 420dpi 1080x2340",
    "pushDeviceType": "GCM",
    "arch": "arm64-v8a",
    "locale": "ru",
    "buildNumber": "6779",
    "deviceName": "Xiaomi 23127PN0CG",
    "deviceLocale": "ru",
    "headerUserAgent": MAX_USER_AGENT_HEADER,
}

OP_INIT = 6
OP_PING = 1
OP_AUTH_REQUEST = 17
OP_AUTH = 18
OP_LOGIN = 19
OP_OK_TOKEN = 158
OP_LOGIN_CHECK_PASSWORD = 115

_HEADER_SIZE = 10
_PROTOCOL_VERSION = 10
_COMPRESSION_THRESHOLD = 32
_MAX_PAYLOAD = 8 << 20
_MAX_DECOMPRESSED = 32 << 20

MAX_FRAME_FLAG_COMPRESSED = 0xFF


class MaxAuthError(Exception):
    """A user-facing MAX login error."""


def _ext_hook(code: int, data: bytes):
    if code == 1:
        try:
            inner = msgpack.unpackb(data, raw=False, strict_map_key=False)
        except Exception:
            return data.hex()
        if isinstance(inner, int) and not isinstance(inner, bool):
            return str(inner)
        return inner
    return data.hex()


def _decompress_lz4_block(src: bytes, max_size: int) -> bytes:
    out = bytearray()
    pos = 0
    size = len(src)
    while pos < size:
        token = src[pos]
        pos += 1
        lit_len = token >> 4
        if lit_len == 15:
            while pos < size:
                b = src[pos]
                pos += 1
                lit_len += b
                if b != 255:
                    break
        if lit_len:
            if pos + lit_len > size or len(out) + lit_len > max_size:
                raise MaxAuthError("Повреждённый ответ MAX")
            out.extend(src[pos : pos + lit_len])
            pos += lit_len
        if pos >= size:
            break
        if pos + 2 > size:
            raise MaxAuthError("Повреждённый ответ MAX")
        offset = src[pos] | (src[pos + 1] << 8)
        pos += 2
        if offset == 0 or offset > len(out):
            raise MaxAuthError("Повреждённый ответ MAX")
        match_len = (token & 0x0F) + 4
        if (token & 0x0F) == 0x0F:
            while pos < size:
                b = src[pos]
                pos += 1
                match_len += b
                if b != 255:
                    break
        if len(out) + match_len > max_size:
            raise MaxAuthError("Слишком большой ответ MAX")
        start = len(out) - offset
        for i in range(match_len):
            out.append(out[start + i])
    return bytes(out)


def _decompress(flag: int, body: bytes) -> bytes:
    if not body:
        return b""
    if flag == 0:
        return body
    if flag == MAX_FRAME_FLAG_COMPRESSED:
        import zstandard

        return zstandard.ZstdDecompressor().decompress(
            body, max_output_size=_MAX_DECOMPRESSED
        )
    # Native server compresses with zstd, LZ4 frame, or a raw LZ4 block.
    if body.startswith(b"\x28\xb5\x2f\xfd"):
        import zstandard

        return zstandard.ZstdDecompressor().decompress(
            body, max_output_size=_MAX_DECOMPRESSED
        )
    if body.startswith(b"\x04\x22\x4d\x18"):
        import lz4.frame

        return lz4.frame.decompress(body)
    return _decompress_lz4_block(body, _MAX_DECOMPRESSED)


def _decode_payload(flag: int, body: bytes) -> dict:
    raw = _decompress(flag, body)
    if not raw:
        return {}
    if len(raw) > _MAX_DECOMPRESSED:
        raise MaxAuthError("Слишком большой ответ MAX")
    value = msgpack.unpackb(raw, raw=False, strict_map_key=False, ext_hook=_ext_hook)
    if not isinstance(value, dict):
        raise MaxAuthError("Неожиданный ответ MAX")
    return value


@dataclass
class _Frame:
    cmd: int
    seq: int
    opcode: int
    body: dict


class MaxConnection:
    """One native MAX TLS connection with native packet framing."""

    def __init__(self, device_id: str, calls_seed: int | None = None):
        self.device_id = device_id
        self.calls_seed = calls_seed
        self.sequence = 0
        self.buffer = bytearray()
        self.closed = False
        self.lock = threading.Lock()
        self._ping_stop = threading.Event()
        self._ping_thread: threading.Thread | None = None
        context = ssl.create_default_context(cafile=MAX_CA_PATH)
        raw = socket.create_connection(
            (MAX_NATIVE_HOST, MAX_NATIVE_PORT), timeout=20
        )
        self.socket = context.wrap_socket(raw, server_hostname=MAX_NATIVE_HOST)
        self.socket.settimeout(30)

    @classmethod
    def connect(cls, device_id: str) -> tuple["MaxConnection", dict]:
        connection = cls(device_id)
        try:
            response = connection.exchange(
                OP_INIT,
                {
                    "mt_instanceid": str(uuid.uuid4()),
                    "userAgent": dict(MAX_NATIVE_AGENT),
                    "clientSessionId": int(time.time()) % 2_147_483_647 + 1,
                    "deviceId": device_id,
                },
            )
            seed = response.get("callsSeed")
            if seed is not None:
                try:
                    connection.calls_seed = int(seed)
                except (TypeError, ValueError):
                    connection.calls_seed = None
            connection._start_ping()
            return connection, response
        except Exception:
            connection.close()
            raise

    def _start_ping(self) -> None:
        if self._ping_thread is not None:
            return

        def loop() -> None:
            while not self._ping_stop.wait(10):
                if self.closed:
                    return
                try:
                    self._send(OP_PING, {"interactive": True})
                except Exception:
                    return

        self._ping_thread = threading.Thread(
            target=loop, name="lalune-max-ping", daemon=True
        )
        self._ping_thread.start()

    def _send(self, opcode: int, payload: dict) -> int:
        body = msgpack.packb(payload, use_bin_type=True)
        if len(body) > _MAX_PAYLOAD:
            raise MaxAuthError("Слишком большой запрос MAX")
        with self.lock:
            self.sequence = (self.sequence + 1) & 0xFFFF
            seq = self.sequence
            if len(body) >= _COMPRESSION_THRESHOLD:
                compressed = lz4.block.compress(body, store_size=False)
                flag = min(255, (len(body) // max(1, len(compressed))) + 1)
                data = compressed
            else:
                flag = 0
                data = body
            packed = ((flag & 0xFF) << 24) | (len(data) & 0x00FFFFFF)
            header = bytes([_PROTOCOL_VERSION, 0]) + struct.pack(
                ">HHI", seq, opcode, packed
            )
            try:
                self.socket.sendall(header + data)
            except OSError as error:
                self.closed = True
                raise MaxAuthError("Соединение MAX закрыто") from error
            return seq

    def _read_frame(self, timeout: float = 30.0) -> _Frame:
        deadline = time.monotonic() + timeout
        while True:
            while len(self.buffer) >= _HEADER_SIZE:
                packed = struct.unpack_from(">I", self.buffer, 6)[0]
                length = packed & 0x00FFFFFF
                if length > _MAX_PAYLOAD:
                    raise MaxAuthError("Повреждённый кадр MAX")
                total = _HEADER_SIZE + length
                if len(self.buffer) < total:
                    break
                header = bytes(self.buffer[:10])
                body = bytes(self.buffer[10:total])
                del self.buffer[:total]
                cmd = header[1]
                seq = struct.unpack_from(">H", header, 2)[0]
                opcode = struct.unpack_from(">H", header, 4)[0]
                flag = (packed >> 24) & 0xFF
                payload = _decode_payload(flag, body)
                return _Frame(cmd, seq, opcode, payload)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise MaxAuthError("MAX не ответил вовремя")
            try:
                self.socket.settimeout(remaining)
                chunk = self.socket.recv(65536)
            except socket.timeout as error:
                raise MaxAuthError("MAX не ответил вовремя") from error
            except OSError as error:
                self.closed = True
                raise MaxAuthError("Соединение MAX закрыто") from error
            if not chunk:
                self.closed = True
                raise MaxAuthError("Соединение MAX закрыто")
            self.buffer.extend(chunk)

    def exchange(self, opcode: int, payload: dict, timeout: float = 30.0) -> dict:
        if self.closed:
            raise MaxAuthError("Сессия MAX истекла, начните вход заново")
        seq = self._send(opcode, payload)
        deadline = time.monotonic() + timeout
        while True:
            remaining = max(0.1, deadline - time.monotonic())
            frame = self._read_frame(remaining)
            if frame.seq != seq or frame.opcode != opcode:
                continue
            if frame.cmd == 1:
                return frame.body
            message = (
                frame.body.get("message")
                or frame.body.get("error")
                or frame.body.get("localizedMessage")
                or "MAX отклонил запрос"
            )
            raise MaxAuthError(str(message))

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        self._ping_stop.set()
        try:
            self.socket.close()
        except Exception:
            pass


def _nested(data: dict, *keys):
    current = data
    for key in keys:
        if not isinstance(current, dict):
            return None
        current = current.get(key)
    return current


def _login_token(response: dict) -> str | None:
    token = _nested(response, "tokenAttrs", "LOGIN", "token")
    if isinstance(token, str) and token:
        return token
    return None


def _register_token(response: dict) -> str | None:
    token = _nested(response, "tokenAttrs", "REGISTER", "token")
    if isinstance(token, str) and token:
        return token
    return None


def _password_challenge(response: dict) -> dict | None:
    challenge = response.get("passwordChallenge")
    if isinstance(challenge, dict) and challenge.get("trackId"):
        return challenge
    return None


def _raise_for_error(response: dict) -> None:
    if _login_token(response) or _register_token(response) or _password_challenge(response):
        return
    error = response.get("error")
    if error is not None:
        message = (
            response.get("message")
            or response.get("localizedMessage")
            or response.get("errorMessage")
            or (error if isinstance(error, str) else "MAX отклонил запрос")
        )
        raise MaxAuthError(str(message))


def normalize_phone(value: str) -> str:
    digits = "".join(ch for ch in value if ch.isdigit())
    if len(digits) < 10 or len(digits) > 15:
        raise MaxAuthError("Введите номер телефона в формате +7...")
    return "+" + digits


def mode_fingerprint(calls_seed: int, device_id: str) -> bytes:
    seed = struct.pack(">q", calls_seed)
    device = device_id.encode("utf-8")
    parts = []
    for digest in (_SIGNATURE_DIGEST, _DEX_DIGEST, _SO_DIGEST):
        hasher = hashlib.sha256()
        hasher.update(digest)
        hasher.update(seed)
        hasher.update(device)
        parts.append(hasher.digest())
    return b"".join(parts)


def chat_cache_fingerprint(calls_seed: int, device_id: str) -> bytes:
    return mode_fingerprint(calls_seed, device_id)


class MaxAuthSession:
    """One native MAX login in progress."""

    def __init__(self, connection: MaxConnection, phone: str, device_id: str, token: str):
        self.connection = connection
        self.phone = phone
        self.device_id = device_id
        self.token = token
        self.track_id: str | None = None
        self.login_token: str | None = None
        self.closed = False

    @classmethod
    def start(cls, phone: str) -> "MaxAuthSession":
        normalized = normalize_phone(phone)
        device_id = secrets.token_hex(8)
        connection, init = MaxConnection.connect(device_id)
        try:
            request = {
                "phone": normalized,
                "type": "START_AUTH",
                "language": "ru",
            }
            if connection.calls_seed is not None:
                request["mode"] = mode_fingerprint(
                    connection.calls_seed, device_id
                )
            response = connection.exchange(OP_AUTH_REQUEST, request)
        except Exception:
            connection.close()
            raise
        _raise_for_error(response)
        token = response.get("token")
        if not isinstance(token, str) or not token:
            connection.close()
            raise MaxAuthError("MAX не выдал временный токен")
        return cls(connection, normalized, device_id, token)

    def resend(self) -> None:
        response = self.connection.exchange(
            OP_AUTH_REQUEST,
            {"phone": self.phone, "type": "RESEND", "language": "ru"},
        )
        _raise_for_error(response)
        token = response.get("token")
        if isinstance(token, str) and token:
            self.token = token

    def verify_code(self, code: str) -> dict:
        code = code.strip()
        if not code:
            raise MaxAuthError("Введите код из сообщения MAX")
        response = self.connection.exchange(
            OP_AUTH,
            {
                "token": self.token,
                "verifyCode": code,
                "authTokenType": "CHECK_CODE",
            },
        )
        _raise_for_error(response)
        challenge = _password_challenge(response)
        if challenge:
            self.track_id = str(challenge["trackId"])
            return {"password": True, "hint": challenge.get("hint") or ""}
        token = _login_token(response)
        if token:
            self.login_token = token
            return {"token": token}
        if _register_token(response):
            raise MaxAuthError(
                "Это новый аккаунт MAX. Зарегистрируйтесь в приложении MAX, "
                "затем повторите вход на сайте."
            )
        raise MaxAuthError("MAX не выдал токен входа")

    def check_password(self, password: str) -> str:
        if not self.track_id:
            raise MaxAuthError("Сессия 2FA не найдена, начните вход заново")
        if not password:
            raise MaxAuthError("Введите пароль MAX")
        response = self.connection.exchange(
            OP_LOGIN_CHECK_PASSWORD,
            {"trackId": self.track_id, "password": password},
        )
        if response.get("error") is not None and not _login_token(response):
            raise MaxAuthError("Неверный пароль MAX")
        token = _login_token(response)
        if not token:
            raise MaxAuthError("MAX не выдал токен входа")
        self.login_token = token
        return token

    def login(self) -> str:
        """Logs in with the device token and returns the (possibly rotated) token.

        Must run on the same connection that completed the phone auth: the
        handshake's callsSeed and the deviceId bind the anti-spoof fingerprint.
        """
        if not self.login_token:
            raise MaxAuthError("Нет токена входа MAX")
        token = self.login_token
        payload = {
            "token": token,
            "interactive": True,
            "exp": {"chatsCountGroups": b"\x0b\x32"},
            "presenceSync": -1,
            "chatsSync": -1,
        }
        if self.connection.calls_seed is not None:
            payload["chatCacheFingerprint"] = chat_cache_fingerprint(
                self.connection.calls_seed, self.device_id
            )
        response = self.connection.exchange(OP_LOGIN, payload)
        error = response.get("error")
        if error is not None and not _login_token(response):
            message = (
                response.get("message")
                or response.get("localizedMessage")
                or response.get("errorMessage")
                or str(error)
            )
            raise MaxAuthError(f"MAX не пустил в аккаунт: {message}")
        rotated = _login_token(response)
        if rotated:
            self.login_token = rotated
            token = rotated
        return token

    def call_token(self) -> str:
        response = self.connection.exchange(OP_OK_TOKEN, {})
        call_token = response.get("token")
        if not isinstance(call_token, str) or not call_token:
            raise MaxAuthError("MAX не выдал токен звонка")
        return call_token

    def wait_for_group(self) -> None:
        self.close()

    def close(self) -> None:
        if self.closed:
            return
        self.closed = True
        try:
            self.connection.close()
        except Exception:
            pass


def normalize_group(value: str) -> str:
    raw = value.strip()
    if raw.startswith("https://") or raw.startswith("http://"):
        from urllib.parse import parse_qs, urlparse

        parsed = urlparse(raw)
        if not parsed.hostname or not parsed.hostname.endswith("max.ru"):
            raise MaxAuthError("Укажите ссылку на группу MAX или её номер")
        segments = [part for part in parsed.path.split("/") if part]
        candidate = ""
        if segments:
            if segments[0] in ("chat", "chats", "c") and len(segments) > 1:
                candidate = segments[1]
            else:
                candidate = segments[0]
        if not candidate:
            for key in ("chat_id", "chatId", "chat", "chat_id_str"):
                values = parse_qs(parsed.query).get(key) or []
                if values:
                    candidate = values[0]
                    break
        raw = candidate
    raw = raw.strip().rstrip("/")
    if not raw or len(raw) > 65:
        raise MaxAuthError("Укажите ссылку на группу MAX или её номер")
    digits = raw[1:] if raw.startswith("-") else raw
    if not digits.isdigit():
        raise MaxAuthError("Некорректный номер группы MAX")
    # MAX group ids are negative; ToTS requires the canonical -<digits> form.
    return f"-{digits}"


def build_profile(token: str, group: str, device_id: str) -> dict:
    return {
        "rawline_accounts": 1,
        "max": [
            {
                "token": token,
                "group": group,
                "device_id": device_id,
                "user_agent": dict(MAX_BINDING_AGENT),
            }
        ],
    }
