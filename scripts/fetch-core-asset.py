#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fetch a pinned core release asset, verify its size and SHA-256."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


RELEASE_MANIFESTS = {
    "csqtt-core": "Core/csqtt-core/release.json",
    "csqtt-219": "Core/csqtt-core/release-2.1.9.json",
    "csqttr-core": "Core/csqttr-core/release.json",
    "RoVS": "Core/RoVS/release.json",
    "ToTS": "Core/ToTS/release.json",
}


def verify(path: Path, info: dict) -> bool:
    if not path.is_file() or path.stat().st_size != info["size"]:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest() == info["sha256"]


def main():
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("core", choices=sorted(RELEASE_MANIFESTS))
    parser.add_argument("asset")
    parser.add_argument("output", type=Path)
    parser.add_argument("--manifest", type=Path)
    args = parser.parse_args()

    manifest_path = args.manifest or (root / RELEASE_MANIFESTS[args.core])
    release = json.loads(manifest_path.read_text())
    info = release["assets"].get(args.asset)
    if info is None:
        raise SystemExit(f"{args.core}: unknown release asset {args.asset!r}")
    if not info.get("sha256") or not info.get("size"):
        raise SystemExit(f"{args.core}/{args.asset}: missing pinned integrity data")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    if verify(args.output, info):
        args.output.chmod(0o755)
        return
    url = f'https://github.com/{release["repository"]}/releases/download/{release["tag"]}/{args.asset}'
    fd, filename = tempfile.mkstemp(prefix=f".{args.core}-", dir=args.output.parent)
    os.close(fd)
    tmp = Path(filename)
    try:
        subprocess.run(
            [
                "curl", "--fail", "--location", "--retry", "3",
                "--connect-timeout", "30", "--max-time", "900",
                "--output", str(tmp), url,
            ],
            check=True,
        )
        if not verify(tmp, info):
            raise SystemExit(f"{args.core}: integrity check failed for {args.asset}")
        os.replace(tmp, args.output)
        args.output.chmod(0o755)
    finally:
        tmp.unlink(missing_ok=True)


if __name__ == "__main__":
    main()
