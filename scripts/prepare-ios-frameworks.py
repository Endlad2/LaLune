#!/usr/bin/env python3
"""Wire the actual iPhoneOS Flutter frameworks into XcodeGen, not a plugin list."""
import json
import plistlib
import re
import sys
from pathlib import Path


def generate(ios):
    release = ios / "Flutter/Release"
    registrant = (ios / "Runner/GeneratedPluginRegistrant.m").read_text()
    required = {"Flutter", "App", *re.findall(r"^\s*@import\s+(\w+)\s*;", registrant, re.M)}
    modules = {}
    for xcframework in sorted(release.glob("*.xcframework")):
        name = xcframework.stem
        if not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", name):
            raise ValueError(f"Unexpected XCFramework name: {name}")
        with (xcframework / "Info.plist").open("rb") as file:
            metadata = plistlib.load(file)
        for lib in metadata["AvailableLibraries"]:
            if (lib["SupportedPlatform"] != "ios" or lib.get("SupportedPlatformVariant")
                    or "arm64" not in lib["SupportedArchitectures"]):
                continue
            identifier = lib["LibraryIdentifier"]
            if not re.fullmatch(r"[A-Za-z0-9_-]+", identifier):
                raise ValueError(f"Unexpected XCFramework slice: {identifier}")
            if lib["LibraryPath"] != f"{name}.framework":
                continue
            path = xcframework / identifier / lib["LibraryPath"]
            if not (path / name).is_file():
                raise ValueError(f"Framework executable missing: {path / name}")
            if name in modules:
                raise ValueError(f"Multiple device slices found for {name}")
            modules[name] = path.relative_to(ios).as_posix()
    missing = required - modules.keys()
    if missing:
        raise ValueError("Missing Flutter iPhoneOS arm64 frameworks: " + ", ".join(sorted(missing)))
    text = (ios / "project.yml").read_text()
    for marker, lines in {
        "# @flutter_search_paths@": [json.dumps("$(PROJECT_DIR)/" + p.rsplit("/", 1)[0]) for p in modules.values()],
        "# @flutter_link_flags@": [flag for name in modules for flag in ('"-framework"', json.dumps(name))],
    }.items():
        if text.count(marker) != 1:
            raise ValueError(f"Missing or duplicate marker {marker}")
        text = text.replace(marker, "\n          ".join("- " + line for line in lines))
    (ios / "project.generated.yml").write_text(text)
    (ios / "flutter-device-frameworks.txt").write_text("\n".join(modules.values()) + "\n")


if __name__ == "__main__":
    try:
        generate(Path(sys.argv[1]))
    except (OSError, ValueError, KeyError) as error:
        sys.exit(str(error))
