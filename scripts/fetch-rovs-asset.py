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

def verify(path, info):
    if not path.is_file() or path.stat().st_size != info["size"]:
        return False
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest() == info["sha256"]

def main():
    release = json.loads((Path(__file__).resolve().parents[1] / "Core/RoVS/release.json").read_text())
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("asset", choices=sorted(release["assets"]))
    p.add_argument("output", type=Path)
    args = p.parse_args()
    tag = release["tag"]
    info = release["assets"][args.asset]
    ios_commit = release.get("iosCommit", release.get("commit"))
    if args.asset == "librovs_ios_core.a" and ios_commit != release.get("commit"):
        raise SystemExit("RoVS iOS revision must match the pinned release commit")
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
        args.output.chmod(0o755)
    finally:
        tmp.unlink(missing_ok=True)

if __name__ == "__main__":
    main()
