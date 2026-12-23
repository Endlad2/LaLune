#!/usr/bin/env python3
"""Verify the assembled iPhoneOS extension, independent of code signing."""
import plistlib
import sys
from pathlib import Path


def check(app, extension):
    app_info = plistlib.loads((app / "Info.plist").read_bytes())
    ext_info = plistlib.loads((extension / "Info.plist").read_bytes())
    if ext_info["CFBundleIdentifier"] != app_info["CFBundleIdentifier"] + ".tunnel":
        raise ValueError("Bundle identifier of tunnel does not match app")
    for key in ("CFBundleVersion", "CFBundleShortVersionString"):
        if ext_info[key] != app_info[key]:
            raise ValueError(f"{key} of tunnel does not match app")
    info = ext_info["NSExtension"]
    if info["NSExtensionPointIdentifier"] != "com.apple.networkextension.packet-tunnel":
        raise ValueError("Extension has the wrong extension point")
    if info["NSExtensionPrincipalClass"] != "LaLuneTunnel.PacketTunnelProvider":
        raise ValueError("PacketTunnelProvider is not the extension entry point")
    if not (extension / ext_info["CFBundleExecutable"]).is_file():
        raise ValueError("Missing embedded extension executable")

    # Panel provisioning is not offered by iOS. Check every nested copy of
    # Flutter resources, not just the app-level asset directory.
    for name in ("panel-server.sh", "panel-terminal.sh", "panel-https.inc"):
        for path in app.rglob(name):
            if path.is_file():
                raise ValueError(f"Unexpected panel installer in iOS bundle: {path}")


if __name__ == "__main__":
    try:
        check(Path(sys.argv[1]), Path(sys.argv[2]))
    except (OSError, ValueError, KeyError) as err:
        sys.exit(f"iOS tunnel package invalid: {err}")
