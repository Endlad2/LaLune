#!/usr/bin/env python3
"""Проверяет, что SPDX-заголовки соответствуют NOTICE."""
import re
import subprocess, sys
from pathlib import Path

# Файлы протокола CSQTT/CSQTTR: их лицензия отличается от Apache.
PROTOCOL_PREFIXES = (
    'Core/csqtt-link/',
    'Core/csqtt_decode.lua',
    'Core/SmartTunnel.lua',
)

SPDX_LINE = re.compile(r'SPDX-License-Identifier:\s*(\S+)')


def is_protocol(path: str) -> bool:
    return any(path == p or path.startswith(p) for p in PROTOCOL_PREFIXES)

tracked = subprocess.run(['git', 'ls-files'], capture_output=True, text=True, check=True).stdout.splitlines()
errors = []
for name in tracked:
    p = Path(name)
    if not p.is_file():
        continue
    try:
        text = p.read_text(encoding='utf-8', errors='ignore')
    except OSError:
        continue
    # Заголовок лицензии всегда стоит в начале файла. Ограничение по строкам
    # (а не по всему тексту) не даёт скрипту найти собственное регулярное
    # выражение и чужие описания лицензий.
    head = '\n'.join(text.splitlines()[:5])
    # Ищем именно объявление в заголовке, а не любое упоминание в тексте:
    # иначе скрипт и документы с описанием лицензий считались бы нарушителями.
    declared = SPDX_LINE.findall(head)
    if not declared:
        continue
    protocol = is_protocol(name)
    expected = 'PolyForm-Noncommercial-1.0.0' if protocol else 'Apache-2.0'
    for value in declared:
        if value != expected:
            errors.append(f'{name}: ожидалось {expected}, найден {value}')

for e in errors:
    print(e, file=sys.stderr)
print(f'checked SPDX headers: {len(errors)} problem(s)')
sys.exit(1 if errors else 0)
