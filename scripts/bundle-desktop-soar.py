#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Add the just-built helper to the desktop ZIPs (never fetch a moving release)."""
from argparse import ArgumentParser
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

parser = ArgumentParser(description=__doc__)
parser.add_argument("archive", type=Path)
parser.add_argument("core", type=Path)
parser.add_argument("--windows-runtime", type=Path, help="ZIP carrying the already verified Wintun payload")
args = parser.parse_args()
name = "lalune-soar.exe" if args.windows_runtime else "lalune-soar"
if not args.archive.is_file():
    parser.error("Desktop ZIP is missing")
if not args.core.is_file() or not args.core.stat().st_size:
    parser.error("Soar core is missing or empty")
with ZipFile(args.archive, "a", compression=ZIP_DEFLATED) as archive:
    payload = {name: args.core.read_bytes()}
    if args.windows_runtime:
        with ZipFile(args.windows_runtime) as runtime:
            for helper in ("wintun.dll", "WINTUN-LICENSE.txt"):
                payload[helper] = runtime.read(helper)
                if not payload[helper]:
                    raise SystemExit(f"Empty Windows runtime file: {helper}")
    if payload.keys() & set(archive.namelist()):
        raise SystemExit("Portable ZIP already has Soar or shared runtime files")
    for filename, data in payload.items():
        member = ZipInfo(filename)
        member.create_system = 3
        member.external_attr = (0o100644 if filename.endswith(".txt") else 0o100755) << 16
        member.compress_type = ZIP_DEFLATED
        archive.writestr(member, data)
with ZipFile(args.archive) as archive:
    bad_member = archive.testzip()
    if bad_member:
        raise SystemExit(f"Bad CRC in ZIP: {bad_member}")
