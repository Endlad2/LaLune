import importlib.util
import plistlib
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("verify", Path(__file__).with_name("verify-ios-tunnel-bundle.py"))
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)


class TunnelBundleTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name) / "LaLune.app"
        self.ext = self.app / "PlugIns/LaLuneTunnel.appex"
        self.ext.mkdir(parents=True)
        app = dict(CFBundleIdentifier="test.example.lalune", CFBundleVersion="8", CFBundleShortVersionString="1.2")
        self.info = app | dict(
            CFBundleIdentifier="test.example.lalune.tunnel",
            CFBundleExecutable="LaLuneTunnel",
            NSExtension={
                "NSExtensionPointIdentifier": "com.apple.networkextension.packet-tunnel",
                "NSExtensionPrincipalClass": "LaLuneTunnel.PacketTunnelProvider",
            },
        )
        (self.app / "Info.plist").write_bytes(plistlib.dumps(app))
        self.write_info()
        (self.ext / "LaLuneTunnel").touch()

    def write_info(self):
        (self.ext / "Info.plist").write_bytes(plistlib.dumps(self.info))

    def test_valid(self):
        verify.check(self.app, self.ext)

    def test_mismatched_version(self):
        self.info["CFBundleVersion"] = "9"
        self.write_info()
        with self.assertRaisesRegex(ValueError, "CFBundleVersion"):
            verify.check(self.app, self.ext)

    def test_missing_executable(self):
        (self.ext / "LaLuneTunnel").unlink()
        with self.assertRaisesRegex(ValueError, "executable"):
            verify.check(self.app, self.ext)

    def test_panel_installer_rejected_in_both_asset_locations(self):
        for relative in (
            "flutter_assets/updater",
            "Frameworks/App.framework/flutter_assets/updater",
        ):
            for name in ("panel-server.sh", "panel-terminal.sh", "panel-https.inc"):
                with self.subTest(relative=relative, name=name):
                    path = self.app / relative / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.touch()
                    try:
                        with self.assertRaisesRegex(ValueError, "Unexpected panel installer"):
                            verify.check(self.app, self.ext)
                    finally:
                        path.unlink()
