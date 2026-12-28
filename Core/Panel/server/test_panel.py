import base64
import datetime as dt
from email.message import Message
import json
import hashlib
import os
import threading
from urllib.error import HTTPError
from urllib.request import Request, urlopen
import io
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import panel


def decode(link):
    payload = link.split("://", 1)[1]
    return base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)).decode()


class PanelTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.db_path = Path(self.temp.name) / "panel.sqlite3"
        panel.initialize(self.db_path)
        self.db = panel.connect(self.db_path)
        self.addCleanup(self.db.close)
        self.handler = panel.Handler.__new__(panel.Handler)
        self.handler.server = SimpleNamespace(host=panel.HostInfo(self.db_path.parent))

    def test_api_rejects_cross_origin_form_media_type(self):
        self.handler.headers = Message()
        self.handler.headers["Content-Type"] = "text/plain"
        with self.assertRaises(panel.PanelError) as error:
            self.handler.json_body()
        self.assertEqual(error.exception.status, 415)

    def test_core_batch_continues_after_failed_core(self):
        host = self.handler.server.host
        items = [{"protocol": name, "state": "queued"} for name in panel.INSTALLABLE_CORES]
        host.core_job = {"state": "running", "items": items}
        with patch.object(host, "action", side_effect=[{"ok": True}, ValueError("занят порт"), {"ok": True}, {"ok": True}, {"ok": True}]) as action:
            host._install_cores(items, "192.0.2.1")
        self.assertEqual([call.args[1] for call in action.call_args_list], ["rovs", "tots", "mrtt", "jorey", "csqttr"])
        result = host.core_status()
        self.assertEqual(result["state"], "done")
        self.assertEqual([item["state"] for item in result["items"]], ["done", "error", "done", "done", "done"])

    def test_rovs_settings_are_verified_before_saving_and_keep_hashes(self):
        self.api("/api/settings/RoVS", "PUT", {
            "url": "https://old.example", "token": "old",
            "host": "vpn.example", "port": "46000", "hashes": "my-hashes",
        })
        new_settings = {
            "url": "https://127.0.0.1:46102", "token": "service-token",
            "host": "192.0.2.1", "port": "46100", "caPem": "fixture",
        }
        with patch.object(panel, "upstream", return_value={}):
            with self.assertRaises(ValueError):
                panel.configure_installed_core(self.db_path, "RoVS", new_settings)
        self.assertEqual(panel.setting(self.db, "RoVS")["token"], "old")
        with patch.object(panel, "upstream", return_value=[]) as probe:
            panel.configure_installed_core(self.db_path, "RoVS", new_settings)
        self.assertEqual(probe.call_args.args[1], "/api/clients")
        saved = panel.setting(self.db, "RoVS")
        self.assertEqual(saved["token"], "service-token")
        self.assertEqual(saved["hashes"], "my-hashes")

    def test_tots_probe_preserves_saved_provider_credentials(self):
        self.api("/api/settings/ToTS", "PUT", {
            "url": "http://127.0.0.1:9080", "token": "old",
            "provider": "jazz", "providerData": {"jazz": {"room": "example"}},
        })
        probe = panel.urllib.error.HTTPError(
            "http://127.0.0.1:9081/v1/configs", 400, "bad request",
            None, io.BytesIO(b"password too short"),
        )
        with patch.object(panel.urllib.request, "build_opener") as opener:
            opener.return_value.open.side_effect = probe
            panel.configure_installed_core(self.db_path, "ToTS", {
                "url": "http://127.0.0.1:9081", "token": "local-admin",
            })
            request = opener.return_value.open.call_args.args[0]
            self.assertEqual(request.headers["Authorization"], "Bearer local-admin")
            self.assertLess(len(json.loads(request.data)["password"]), 8)
        saved = panel.setting(self.db, "ToTS")
        self.assertEqual(saved["provider"], "jazz")
        self.assertEqual(saved["providerData"], {"jazz": {"room": "example"}})
        self.assertEqual(saved["url"], "http://127.0.0.1:9081")

    def test_worker_only_passes_credentials_to_configuration_callback(self):
        host = self.handler.server.host
        items = [{"protocol": "MRTT", "state": "queued"}]
        host.core_job = {"state": "running", "items": items}
        detected = {"url": "https://127.0.0.1:56100", "token": "secret"}
        saved = []
        with patch.object(host, "action", return_value={"ok": True, "management": detected}):
            host._install_cores(items, "192.0.2.1", lambda name, config: saved.append((name, config)))
        self.assertEqual(saved, [("MRTT", detected)])
        result = host.core_status()["items"][0]["result"]
        self.assertTrue(result["configured"])
        self.assertNotIn("management", result)
        self.assertNotIn("secret", json.dumps(result))

    def test_password_login_uses_cookie_and_logout_revokes_it(self):
        salt = bytes(16)
        verifier = hashlib.pbkdf2_hmac("sha256", b"test-password", salt, 310_000).hex()
        with patch.dict(os.environ, {"PANEL_LOGIN_HASH": f"{salt.hex()}:{verifier}"}):
            server = panel.create_server(("127.0.0.1", 0), self.db_path, self.db_path.parent, "test-admin")
        threading.Thread(target=server.serve_forever, daemon=True).start()
        def request(path, body=None, cookie=""):
            headers = {"Content-Type": "application/json", "Cookie": cookie}
            data = None if body is None else json.dumps(body).encode()
            return urlopen(Request(f"http://127.0.0.1:{server.server_port}/api/{path}", headers=headers, data=data), timeout=3)
        try:
            with self.assertRaises(HTTPError) as denied:
                request("groups")
            self.assertEqual(denied.exception.code, 401)
            self.assertIsNone(denied.exception.headers.get("WWW-Authenticate"))
            denied.exception.close()
            with request("auth/login", {"username": "admin", "password": "test-password"}) as response:
                headers = response.headers["Set-Cookie"]
                self.assertIn("HttpOnly; Secure; SameSite=Strict", headers)
                cookie = headers.split(";", 1)[0]
            with request("groups", cookie=cookie) as response:
                self.assertEqual(json.load(response), {"groups": []})
            with request("auth/logout", {}, cookie=cookie):
                pass
            with self.assertRaises(HTTPError) as logged_out:
                request("groups", cookie=cookie)
            logged_out.exception.close()
        finally:
            server.shutdown()
            server.server_close()

    def test_tots_inline_patch_preserves_other_data_and_hides_wb_session(self):
        basic = {"url": "http://127.0.0.1:9080", "token": "token", "provider": "wb-chat"}
        self.api("/api/settings/ToTS", "PUT", {
            **basic, "providerData": {"telemost": {"room": "kept"}},
        })
        session = json.dumps({"version": 1, "user_id": "owner", "access_token": "secret"})
        self.api("/api/settings/ToTS", "PUT", {
            **basic, "token": "", "providerPatch": {"wb-chat": {"client_user_id": "guest"}},
            "wbSession": session,
        })
        stored = panel.setting(self.db, "ToTS")
        self.assertEqual(stored["providerData"]["telemost"], {"room": "kept"})
        self.assertEqual(stored["wbSession"], session)
        visible = self.api("/api/settings", "GET")[1]["ToTS"]
        self.assertEqual(visible["wbSession"], "")
        self.assertEqual(visible["wbAccount"], "owner")

    def test_metrics_are_sampled(self):
        status, metrics = self.api("/api/metrics", "GET")
        self.assertEqual(status, 200)
        self.assertGreater(metrics["memory"]["total"], 0)
        self.assertGreater(metrics["disk"]["total"], 0)
        self.assertGreater(metrics["process_memory"], 0)

    def test_rovs_traffic_quota_disables_profile(self):
        self.api("/api/settings/RoVS", "PUT", {
            "url": "https://management.example", "token": "test-key",
            "host": "example.test", "port": "46000",
        })
        with patch.object(panel, "upstream", side_effect=lambda _, __, body: {"password": body["password"]}):
            _, item = self.api("/api/configs", "POST", {
                "name": "Тест", "protocol": "RoVS", "days": 30,
                "traffic_gib": 1, "provider_options": {"hashes": ""},
                "preset_label": "Без хешей",
            })
        password = panel.url.parse_qs(panel.url.urlsplit(item["link"]).query)["password"][0]
        with patch.object(panel, "upstream", side_effect=[
            [{"password": password, "up": 1024 ** 3, "down": 1, "active_sessions": 1}],
            {"ok": True, "updated": 1},
        ]) as core:
            self.assertEqual(panel.enforce_rovs_quotas(self.db_path), 1)
            self.assertEqual(core.call_args.args[2], {"active": False, "passwords": [password]})
        self.assertEqual(self.api("/api/configs", "GET")[1]["configs"][0]["quota_reached"], 1)
        self.assertEqual(self.api("/api/provider-presets", "GET")[1]["presets"][0]["label"], "Без хешей")

    def api(self, path, method, body=None):
        self.handler.json_body = lambda: body
        with self.db:
            return self.handler.api(self.db, path, method)

    def test_native_rovs_and_csqttr_registration(self):
        for protocol in ("RoVS", "CSQTTR"):
            with self.subTest(protocol=protocol):
                self.api("/api/settings/" + protocol, "PUT", {
                    "url": "https://management.example", "token": "test-key",
                    "host": "vpn.example", "port": "46000", "hashes": "",
                })
                def provision(settings, route, body):
                    self.assertEqual(route, "/api/clients")
                    self.assertEqual(body["days"], 0)
                    self.assertEqual(body["peer_port"], 46000)
                    return {"password": body["password"], "reload_error": None}
                with patch("panel.upstream", side_effect=provision):
                    status, item = self.api("/api/configs", "POST", {
                        "protocol": protocol, "name": protocol, "expiry": "0",
                    })
                self.assertEqual(status, 201)
                self.assertEqual(item["expiry"], 0)
                self.assertTrue(item["link"].startswith(protocol.lower() + "://connect?"))
                self.assertEqual(decode(item["import"]), item["link"])

    def test_tots_creation_supplies_missing_primary_provider_data(self):
        self.api("/api/settings/ToTS", "PUT", {
            "url": "http://tots:9080", "token": "test-key",
            "provider": "vk-workspace", "providerData": "{}",
        })
        def provision(settings, route, body):
            self.assertEqual(route, "/v1/configs")
            self.assertEqual(body["provider"], "vk-workspace")
            self.assertEqual(body["provider_data"], {"vk-workspace": {}})
            return {"uri": "tots://YWJj", "expires_at": "9999-12-31T23:59:59+00:00"}
        with patch("panel.upstream", side_effect=provision):
            status, item = self.api("/api/configs", "POST", {
                "protocol": "ToTS", "name": "Workspace", "expiry": "0",
            })
        self.assertEqual(status, 201)
        self.assertEqual(item["link"], "tots://YWJj")

    def test_tots_empty_telemost_uses_workspace_fallback(self):
        self.api("/api/settings/ToTS", "PUT", {
            "url": "http://tots:9080", "token": "test-key",
            "provider": "telemost", "providerData": "{}",
        })
        def provision(settings, route, body):
            self.assertEqual(route, "/v1/configs")
            self.assertEqual(body["provider"], "vk-workspace")
            self.assertEqual(body["provider_data"], {"vk-workspace": {}})
            return {"uri": "tots://YWJj", "expires_at": "9999-12-31T23:59:59+00:00"}
        with patch("panel.upstream", side_effect=provision):
            status, item = self.api("/api/configs", "POST", {
                "protocol": "ToTS", "name": "Workspace", "expiry": "0",
            })
        self.assertEqual(status, 201)
        self.assertEqual(item["link"], "tots://YWJj")

    def test_tots_permanent_native_response(self):
        self.api("/api/settings/ToTS", "PUT", {
            "url": "http://tots:9080", "token": "test-key",
            "provider": "telemost", "providerData": '{"telemost":{}}',
        })
        def provision(settings, route, body):
            self.assertEqual(route, "/v1/configs")
            self.assertEqual(body["valid_days"], 0)
            return {"uri": "tots://YWJj", "expires_at": "9999-12-31T23:59:59+00:00"}
        with patch("panel.upstream", side_effect=provision):
            _, item = self.api("/api/configs", "POST", {
                "protocol": "ToTS", "name": "Unlimited", "expiry": "0",
            })
        self.assertEqual(item["link"], "tots://YWJj")
        self.assertEqual(item["upstream_expiry"], "")

    def test_jorey_issues_distinct_credentials_and_preserves_group_metadata(self):
        self.api("/api/settings/Jorey", "PUT", {
            "url": "http://jorey:9081", "token": "admin-secret",
            "wss": "192.0.2.1:4141", "https": "192.0.2.1:4142",
            "tlsName": "jorey.example", "caPem": "-----BEGIN CERTIFICATE-----...",
        })
        self.assertEqual(self.api("/api/settings", "GET")[1]["Jorey"]["token"], "")
        _, group = self.api("/api/groups", "POST", {"name": "Home"})
        expiry = str((panel.NOW() + dt.timedelta(days=2)).date())
        with patch("panel.upstream", return_value={"client_id": "1" * 32, "psk": "2" * 64}) as upstream:
            _, item = self.api("/api/configs", "POST", {
                "protocol": "Jorey", "name": "Laptop", "expiry": expiry, "group_id": group["id"],
            })
        self.assertEqual(upstream.call_args.args[1:], ("/v1/clients", {"expiry": panel.day(expiry)}))
        self.assertEqual(json.loads(decode(item["link"]))["psk"], "2" * 64)
        _, changed = self.api("/api/configs/" + item["id"], "PUT", {"name": "Desktop"})
        self.assertEqual((changed["name"], changed["subscription"], changed["link"]),
                         ("Desktop", item["subscription"], item["link"]))
        self.assertIsNone(changed["group_id"])

    def test_upstream_error_does_not_create_local_record(self):
        with self.assertRaises(panel.PanelError):
            self.api("/api/configs", "POST", {"protocol": "RoVS", "name": "Client", "expiry": "0"})
        self.assertEqual(self.api("/api/configs", "GET")[1], {"configs": []})


if __name__ == "__main__":
    unittest.main()
