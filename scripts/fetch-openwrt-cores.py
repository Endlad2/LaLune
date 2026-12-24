#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fetch the pinned OpenWRT core binaries for one LaLune ABI."""
import argparse
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile


def main():
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("abi", choices=[
        "aarch64", "x86_64", "i386", "armv7", "armv5", "mips", "mipsel_24kc",
    ])
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    args.dest.mkdir(parents=True, exist_ok=True)
    fetcher = root / "scripts/fetch-core-asset.py"

    def fetch(core: str, asset: str, output: Path):
        subprocess.run(
            [sys.executable, str(fetcher), core, asset, str(output)],
            check=True,
        )

    for output, core in [
        ("csqtt-client", "csqtt-core"),
        ("csqttr-client", "csqttr-core"),
        ("rovs-client", "RoVS"),
    ]:
        fetch(core, f"client-openwrt-{args.abi}", args.dest / output)
        (args.dest / output).chmod(0o755)

    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / f"tots-openwrt-{args.abi}.tar.gz"
        fetch("ToTS", archive.name, archive)
        with tarfile.open(archive, "r:gz") as bundle:
            member = None
            for candidate in bundle.getmembers():
                name = candidate.name.removeprefix("./")
                if name == "usr/bin/tots-openwrt":
                    member = candidate
                    break
            if member is None:
                raise SystemExit(f"{archive.name}: usr/bin/tots-openwrt is missing")
            source = bundle.extractfile(member)
            if source is None:
                raise SystemExit(f"{archive.name}: cannot read usr/bin/tots-openwrt")
            target = args.dest / "tots-openwrt"
            target.write_bytes(source.read())
            target.chmod(0o755)


if __name__ == "__main__":
    main()
