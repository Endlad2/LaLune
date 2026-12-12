import base64
import datetime as dt
import json
import tempfile
import unittest
from pathlib import Path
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
