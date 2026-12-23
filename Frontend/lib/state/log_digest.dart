// SPDX-License-Identifier: Apache-2.0
//
// Короткий читаемый лог: превращает поток сырых строк backend/ядра в
// несколько понятных фраз. Шум (сотни строк TURN/DTLS на подключение)
// отбрасывается, повторы сворачиваются в один пункт со счётчиком, а важные
// события (подключение, ошибки VK, отклонение потоков и т. п.) пишутся
// одной фразой. Сырые строки остаются доступны в режиме «Подробно».

import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;

enum DigestLevel { ok, info, warn, error }

class DigestEntry {
  final String key;
  final DigestLevel level;

  /// Текст; `{n}` заменяется счётчиком/числом последнего значения.
  final String template;
  final int count;
  final String value;

  /// Время последнего события (ЧЧ:ММ:СС); пусто, если неизвестно.
  final String time;

  const DigestEntry({
    required this.key,
    required this.level,
    required this.template,
    this.count = 1,
    this.value = '',
    this.time = '',
  });

  String get text {
    var t = template;
    // «×{n}» показываем только когда было больше одного повтора.
    if (count <= 1) t = t.replaceAll(RegExp(r'\s*×\{n\}'), '');
    if (t.contains('{n}')) {
      return t.replaceAll('{n}', value.isNotEmpty ? value : '$count');
    }
    return t;
  }

  /// Показывать «×N» отдельно, если счётчик не встроен в текст.
  bool get showRepeat => count > 1 && !template.contains('{n}');

  DigestEntry copyWith({
    int? count,
    String? value,
    DigestLevel? level,
    String? time,
  }) => DigestEntry(
    key: key,
    level: level ?? this.level,
    template: template,
    count: count ?? this.count,
    value: value ?? this.value,
    time: time ?? this.time,
  );
}

class _Rule {
  final RegExp pattern;
  final String? key; // null — отбросить строку
  final DigestLevel level;
  final String template;

  /// Счётчик берётся из первой группы regexp (последнее значение), иначе
  /// считаем количество срабатываний.
  final bool useCapture;

  const _Rule(
    this.pattern,
    this.key,
    this.level,
    this.template, {
    this.useCapture = false,
  });
}

final List<_Rule> _rules = [
  // --- шум ядра: отбрасываем полностью ---
  _Rule(RegExp(r'\[TURN\]'), null, DigestLevel.info, ''),
  _Rule(
    RegExp(r'\[СЕССИЯ #?\d+\] (Relay:|\[DIRECT\])'),
    null,
    DigestLevel.info,
    '',
  ),
  _Rule(
    RegExp(r'\[СЕССИЯ #?\d+\] DTLS: (старт|полёт|рукопожатие)'),
    null,
    DigestLevel.info,
    '',
  ),
  _Rule(RegExp(r'\[КЛИЕНТ\]'), null, DigestLevel.info, ''),
  _Rule(RegExp(r'\[WRAP\]'), null, DigestLevel.info, ''),
  _Rule(RegExp(r'\[VK\] Запрос по хешу'), null, DigestLevel.info, ''),
  _Rule(
    RegExp(r'\[STREAM \d+\] \[VKCalls\] (Identity|step\d)'),
    null,
    DigestLevel.info,
    '',
  ),
  _Rule(RegExp(r'\[КРЕД #?\d+\] (OK|Запрос)'), null, DigestLevel.info, ''),
  _Rule(RegExp(r'\[LUA\]'), null, DigestLevel.info, ''),
  // Предупреждение системного линкера Android о флагах .so — не про приложение.
  _Rule(RegExp(r'WARNING: linker:'), null, DigestLevel.info, ''),
  _Rule(RegExp(r'SMART-TUNNEL'), null, DigestLevel.info, ''),
  _Rule(
    RegExp(r'^\s*\[CORE\] starting|core starting|\[CORE\] \[CORE\] starting'),
    null,
    DigestLevel.info,
    '',
  ),
  _Rule(
    RegExp(r'Нефатальная ошибка разбора TUNCONF: превышен лимит потоков'),
    'limit',
    DigestLevel.error,
    'Сервер отклонил параметры потока (×{n}). Проверьте согласованное число Workers и версии клиента и сервера',
  ),

  _Rule(
    RegExp(r'\[BACKEND\] .*started'),
    'backend',
    DigestLevel.ok,
    'Backend запущен',
  ),

  // --- события, которые стоит показать ---
  _Rule(
    RegExp(r'\[VK Auth\] Success|VKCalls\] SUCCESS'),
    'vkauth',
    DigestLevel.ok,
    'VK: авторизация успешна',
  ),
  _Rule(
    RegExp(r'api\.vk\.(me|com).*|\[КРЕД #?\d+\] Ошибка'),
    'vkerr',
    DigestLevel.error,
    'VK: нет связи (проверьте доступность VK) ×{n}',
  ),
  _Rule(
    RegExp(r'\[ВОРКЕР #?\d+\] \[READY\]'),
    'ready',
    DigestLevel.ok,
    'Потоки готовы: {n}',
  ),
  _Rule(RegExp(r'\[ВОРКЕР #?\d+\] Конфиг получен'), null, DigestLevel.info, ''),
  _Rule(
    RegExp(r'SRTP: DTLS-SRTP'),
    'dtls',
    DigestLevel.info,
    'Защищённых сессий: {n}',
  ),
  _Rule(
    RegExp(r'DTLS: повтор'),
    'dtlswait',
    DigestLevel.warn,
    'Сервер не отвечает на рукопожатие ×{n}',
  ),
  _Rule(
    RegExp(r'\[GETCONF\]\[RETRY\] Нет подтверждения, (\d+)'),
    'getconf',
    DigestLevel.warn,
    'Сервер не подтверждает конфигурацию (попыток: {n})',
    useCapture: true,
  ),
  _Rule(
    RegExp(r'\[ОЖИДАНИЕ\] Порт|\[АВТО-ПОРТ\]|Address already in use'),
    'port',
    DigestLevel.warn,
    'Порт ядра занят ×{n}',
  ),
  _Rule(
    RegExp(r'\[ОШИБКА\] Даунлинк'),
    'downlink',
    DigestLevel.warn,
    'Потеря пакетов от сервера ×{n}',
  ),
  _Rule(
    RegExp(r'\[CORE\] process exited'),
    'exit',
    DigestLevel.info,
    'Ядро остановлено',
  ),
  _Rule(
    RegExp(r'\[VPN\] connecting using (.+)'),
    'connecting',
    DigestLevel.info,
    'Подключение: {n}',
    useCapture: true,
  ),
  _Rule(
    RegExp(r'\[VPN\] timeout'),
    'timeout',
    DigestLevel.error,
    'Подключение не удалось: сервер не отвечает',
  ),
];

final RegExp _stats = RegExp(
  r'\[СТАТИСТИКА\] Активных: (\d+) \| Трафик: ([\d.,]+) МБ',
);
final RegExp _tag = RegExp(r'^\s*(\[[^\]]*\]\s*)+');
final RegExp _errorWord = RegExp(
  r'error|exception|ошибк|не удалось|failed',
  caseSensitive: false,
);

final _terminalEscape = RegExp(r'[\x1b]\[[0-?]*[ -/]*[@-~]');
final _totsTracing = RegExp(
  r'^(?:\d{4}-\d{2}-\d{2}T(\d{2}:\d{2}:\d{2})(?:\.\d+)?Z\s+)?'
  r'(TRACE|DEBUG|INFO|WARN|ERROR)\s+(tots_[\w:]+):\s*',
);

String cleanLogLine(String line) => line.replaceAll(_terminalEscape, '').trim();

RegExpMatch? totsTracingPrefix(String line) =>
    _totsTracing.firstMatch(line.replaceFirst(RegExp(r'^\[CORE\]\s*'), ''));

Map<String, String> get _totsProviderNames =>
    defaultTargetPlatform == TargetPlatform.iOS
        ? _iosTotsProviderNames
        : _standardTotsProviderNames;

final _iosTotsProviderNames = {
  ..._standardTotsProviderNames,
  'vk': 'Мессенджер Паши',
  'vk_workspace': 'Workspace Паши',
  'max': 'Мессенджер, который ловит даже на парковке',
};

const _standardTotsProviderNames = {
  'vk': 'VK',
  'vk_workspace': 'VK Workspace',
  'max': 'MAX',
  'jazz': 'Jazz',
  'telemost': 'Телемост',
  'ya_docs': 'Ya Docs',
  'mail_docs': 'Mail Docs',
  'wb_chat': 'ВБ Чат',
  'cups': 'Cups',
};

final _workerCounts = RegExp(r'\b(workers(?:_\w+)?)=(\d+)\b');
final _workerProvider = RegExp(r'\bprovider="?([\w-]+)"?');
final _turnCode = RegExp(r'\bTURN\b.*?\b(486|508|441)\b', caseSensitive: false);
final _workerNoise = RegExp(
  r'^worker (?:connecting|reconnecting)\b',
  caseSensitive: false,
);
final _workerReady = RegExp(r'^worker connected\b', caseSensitive: false);
final _totsTun = RegExp(r'^\[VPN\] ToTS TUN connected; .*\bMTU=(\d+)\b');
final _totsTraffic = RegExp(r'\btun_(rx|tx)_mb=(\d+(?:\.\d+)?)\b');

final _workerFailed = RegExp(
  r'^worker connection failed\b',
  caseSensitive: false,
);
final _workerTimeout = RegExp(
  r'timed?\s*out|timeout|deadline',
  caseSensitive: false,
);

String? summarizeTotsStatus(String message) {
  if (!message.startsWith('ToTS status ')) return null;
  final counts = {
    for (final match in _workerCounts.allMatches(message))
      match.group(1)!: match.group(2)!,
  };
  final active = counts['workers'];
  if (active == null) return null;
  final target = counts['workers_target'];
  final providers = [
    for (final entry in _totsProviderNames.entries)
      if (counts['workers_${entry.key}'] case final value? when value != '0')
        '${entry.value} $value',
  ];
  final total = target == null || target == '0' ? active : '$active/$target';
  final detail = providers.isEmpty ? '' : ' · ${providers.join(' · ')}';
  final traffic = {
    for (final match in _totsTraffic.allMatches(message))
      match.group(1)!: double.parse(match.group(2)!),
  };
  final rx = traffic['rx'];
  final tx = traffic['tx'];
  final usage =
      rx != null && tx != null
          ? ' · трафик ядра: ↓ ${rx.toStringAsFixed(2)} / ↑ ${tx.toStringAsFixed(2)} МБ'
          : '';
  return 'Воркеры ToTS $total$usage$detail';
}

/// Сворачивает сырые строки в короткий список (старые → новые).
List<DigestEntry> digestLogs(
  List<String> raw, {
  int maxEntries = 40,
  List<String>? times,
}) {
  final out = <DigestEntry>[];
  DigestEntry? stats;

  var currentTime = '';
  var connection = 0;

  void emit(
    String key,
    DigestLevel level,
    String template, {
    String? capture,
    bool group = false,
  }) {
    final idx = out.lastIndexWhere((e) => e.key == key);
    // Один пункт на ключ рядом с предыдущим: считаем повторы, обновляем значение.
    if (idx >= 0 && (group || idx >= out.length - 3)) {
      final e = out[idx];
      final updated = e.copyWith(
        count: e.count + 1,
        value: capture ?? '${e.count + 1}',
        level: level,
        time: currentTime,
      );
      if (group) {
        out.removeAt(idx);
        out.add(updated);
      } else {
        out[idx] = updated;
      }
      return;
    }
    out.add(
      DigestEntry(
        key: key,
        level: level,
        template: template,
        value: capture ?? '1',
        time: currentTime,
      ),
    );
  }

  outer:
  for (var index = 0; index < raw.length; index++) {
    final s = cleanLogLine(raw[index]);
    if (s.isEmpty) continue;
    currentTime = (times != null && index < times.length) ? times[index] : '';

    if (s.contains('[VPN] connecting') || s.contains('[CORE] process exited')) {
      connection++;
      stats = null;
    }
    final tun = _totsTun.firstMatch(s);
    if (tun != null) {
      emit(
        'tots:$connection:tun',
        DigestLevel.info,
        'ToTS TUN MTU=${tun.group(1)}',
      );
      continue;
    }
    final trace = totsTracingPrefix(s);
    if (trace != null) {
      final message = trace.input.substring(trace.end);
      final summary = summarizeTotsStatus(message);
      if (summary != null) {
        stats = DigestEntry(
          key: 'stats',
          level: DigestLevel.info,
          template: summary,
          time: currentTime,
        );
        continue;
      }
      final level = switch (trace.group(2)) {
        'WARN' => DigestLevel.warn,
        'ERROR' => DigestLevel.error,
        _ => DigestLevel.info,
      };
      final text = message.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (_workerNoise.hasMatch(text)) continue;
      if (_workerReady.hasMatch(text)) {
        final provider = _workerProvider.firstMatch(text)?.group(1);
        final name = _totsProviderNames[provider?.replaceAll('-', '_')] ?? provider;
        final label = name == null ? '' : ' · $name';
        emit(
          'tots:$connection:ready:$provider',
          DigestLevel.ok,
          'Потоки готовы: {n}$label',
        );
        continue;
      }
      if (_workerFailed.hasMatch(text)) {
        final provider = _workerProvider.firstMatch(text)?.group(1);
        final name = _totsProviderNames[provider?.replaceAll('-', '_')] ??
            provider?.toUpperCase();
        final scope = name == null ? 'ToTS' : 'ToTS · $name';
        final code = _turnCode.firstMatch(text)?.group(1);
        final (category, reason) = switch (code) {
          '486' => ('quota', 'достигнут лимит подключений TURN (486)'),
          '508' => ('capacity', 'у TURN-сервера нет свободных ресурсов (508)'),
          '441' => ('credentials', 'TURN отклонил данные доступа (441)'),
          _ when _workerTimeout.hasMatch(text) => (
            'timeout',
            'сервер не ответил вовремя',
          ),
          _ => ('connection', 'не удалось подключить воркер'),
        };
        emit(
          'tots:$connection:$provider:$category',
          level == DigestLevel.error ? level : DigestLevel.warn,
          '$scope: $reason ×{n}',
          group: true,
        );
        continue;
      }
      if (text.isNotEmpty) emit('tots:$text', level, text);
      continue;
    }

    final st = _stats.firstMatch(s);
    if (st != null) {
      stats = DigestEntry(
        key: 'stats',
        level: DigestLevel.info,
        template: 'Сессий: ${st.group(1)}, трафик ядра: ${st.group(2)} МБ',
        time: currentTime,
      );
      continue;
    }

    for (final rule in _rules) {
      final m = rule.pattern.firstMatch(s);
      if (m == null) continue;
      if (rule.key == null) continue outer;
      final capture = rule.useCapture && m.groupCount >= 1 ? m.group(1) : null;
      emit(rule.key!, rule.level, rule.template, capture: capture);
      continue outer;
    }

    // Остальное: ошибки показываем всегда, прочее — укороченно.
    final msg = s.replaceFirst(_tag, '').trim();
    final shown = msg.isEmpty ? s : msg;
    final short = shown.length > 120 ? '${shown.substring(0, 117)}…' : shown;
    final isErr = _errorWord.hasMatch(s);
    emit('raw:$short', isErr ? DigestLevel.error : DigestLevel.info, short);
  }

  if (stats != null) out.add(stats);
  return out.length > maxEntries ? out.sublist(out.length - maxEntries) : out;
}
