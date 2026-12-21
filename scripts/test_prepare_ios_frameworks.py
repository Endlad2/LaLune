import importlib.util
import plistlib
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("prepare", Path(__file__).with_name("prepare-ios-frameworks.py"))
prepare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prepare)


class FrameworksTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "Runner").mkdir()
        (self.root / "Runner/GeneratedPluginRegistrant.m").write_text("@import sensors_plus;\n")
        (self.root / "project.yml").write_text(
            "paths:\n  # @flutter_search_paths@\nflags:\n  # @flutter_link_flags@\n"
        )
        self.add_framework("App")
        self.add_framework("Flutter")

    def add_framework(self, name, simulator=False):
        root = self.root / f"Flutter/Release/{name}.xcframework"
        fmt = "ios-arm64-simulator" if simulator else "ios-arm64"
        binary = root / fmt / f"{name}.framework" / name
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.touch()
        lib = dict(SupportedPlatform="ios", SupportedArchitectures=["arm64"],
                   LibraryPath=f"{name}.framework", LibraryIdentifier=fmt)
        if simulator:
            lib["SupportedPlatformVariant"] = "simulator"
        (root / "Info.plist").write_bytes(plistlib.dumps({"AvailableLibraries": [lib]}))

    def test_links_new_plugin_and_embeds_device_slices_only(self):
        self.add_framework("sensors_plus")
        self.add_framework("test_sim", simulator=True)
        prepare.generate(self.root)
        project = (self.root / "project.generated.yml").read_text()
        self.assertIn('"-framework"\n          - "sensors_plus"', project)
        self.assertNotIn("test_sim", project)
        self.assertIn(
            "Flutter/Release/sensors_plus.xcframework/ios-arm64/sensors_plus.framework",
            (self.root / "flutter-device-frameworks.txt").read_text(),
        )

    def test_missing_device_framework_is_fatal(self):
        self.add_framework("sensors_plus", simulator=True)
        with self.assertRaisesRegex(ValueError, "iPhoneOS arm64 frameworks: sensors_plus"):
            prepare.generate(self.root)
