#!/usr/bin/env python3
"""Reproduce the bundled Flutter themes from historical LaLune artwork."""
from io import BytesIO
from pathlib import Path
from subprocess import check_output
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'Assets' / 'themes'
# Pin the content sources; don't accidentally overwrite a season with HEAD art.
REVISIONS = {
    'Default': 'd563db935a98641b19d3718d59e337b3017c9ef0',
    'Halloween': 'e40d158ff29c38132e1b8734392278a1508bf71c',
    'Christmas': 'd86d1da438ac5f29ebee208423f012ebf3ff76e1',
}
ART = ('background.png', 'connect.png', 'settings.png', 'info.png', 'logs.png')
COMMON = {
    'lune.png': REVISIONS['Default'], 'max_qr.jpg': REVISIONS['Christmas'],
    'icons/default_vpn.png': REVISIONS['Christmas'],
    'icons/trash.png': REVISIONS['Christmas'],
}

OUT.mkdir(parents=True, exist_ok=True)
for season, ref in REVISIONS.items():
    with ZipFile(OUT / f'{season}.zip', 'w') as archive:
        for path, origin in sorted({**dict.fromkeys(ART, ref), **COMMON}.items()):
            data = check_output(['git', 'show', f'{origin}:Assets/{path}'], cwd=ROOT)
            # The original nav icons exceed 1,000px. They are drawn at ~28dp.
            # Keep full-resolution wallpaper, but encode it for a smaller bundle.
            if path in ART or path == 'lune.png':
                im = Image.open(BytesIO(data))
                output = BytesIO()
                if path == 'background.png':
                    path = 'background.webp'
                    im.save(output, 'WEBP', quality=91, method=6)
                else:
                    limit = 512 if path == 'lune.png' else 192
                    im.thumbnail((limit, limit), Image.Resampling.LANCZOS)
                    im.save(output, 'PNG', optimize=True)
                data = output.getvalue()
            info = ZipInfo(path)
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            archive.writestr(info, data, compress_type=ZIP_DEFLATED, compresslevel=6)
