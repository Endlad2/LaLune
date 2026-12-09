#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fetch a pinned RoVS release asset, verify it, and install it atomically."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import re
import urllib.request

def verify(path, info):
    if not path.is_file() or path.stat().st_size != info["size"]:
        return False
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest() == info["sha256"]

def resolve_ios(release):
    # The old iOS archive lacks working stop/status. Never silently fall back.
    url = f'https://api.github.com/repos/{release["repository"]}/releases?per_page=100'
    request = urllib.request.Request(url, headers={"User-Agent": "LaLune-CI", "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(request, timeout=30) as response:
        releases = json.load(response)
    for item in releases:
        if item.get("draft") or item.get("target_commitish") != release["iosCommit"]:
            continue
        for asset in item.get("assets", []):
            if asset.get("name") != "librovs_ios_core.a":
                continue
            digest = asset.get("digest") or ""
            if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest) or asset.get("size", 0) <= 0:
                raise SystemExit("RoVS iOS release asset is missing a verified digest")
            return item["tag_name"], {"sha256": digest.split(":")[1], "size": asset["size"]}
    raise SystemExit(f'RoVS iOS release for {release["iosCommit"]} is not published yet')

def main():
    release = json.loads((Path(__file__).resolve().parents[1] / "Core/RoVS/release.json").read_text())
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("asset", choices=sorted(release["assets"]))
    p.add_argument("output", type=Path)
    args = p.parse_args()
    tag = release["tag"]
    info = release["assets"][args.asset]
    if args.asset == "librovs_ios_core.a" and release.get("iosCommit"):
        tag, info = resolve_ios(release)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    if verify(args.output, info):
        return
    url = f'https://github.com/{release["repository"]}/releases/download/{tag}/{args.asset}'
    fd, filename = tempfile.mkstemp(prefix=".rovs-", dir=args.output.parent)
    os.close(fd)
    tmp = Path(filename)
    try:
        subprocess.run(["curl", "--fail", "--location", "--retry", "3", "--connect-timeout", "30",
                        "--max-time", "600", "--output", str(tmp), url], check=True)
        if not verify(tmp, info):
            raise SystemExit(f"RoVS asset integrity check failed: {args.asset}")
        os.replace(tmp, args.output)
    finally:
        tmp.unlink(missing_ok=True)

if __name__ == "__main__":
    main()
