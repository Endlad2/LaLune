import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/state/log_digest.dart';

List<String> _texts(List<String> raw) =>
    digestLogs(raw).map((e) => e.text).toList();

void main() {
  test('ToTS short logs strip tracing metadata and summarize worker counts', () {
    final entries = digestLogs([
      '[CORE] 2026-12-11T13:00:00Z \x1b[33mWARN\x1b[0m tots_android::workers: TURN candidate failed',
      '[CORE] 2026-12-11T13:00:05Z INFO tots_android::workers: ToTS status '
          'workers=50 workers_target=50 workers_max=25 workers_vk_workspace=25',
    ]);
    expect(entries.first.level, DigestLevel.warn);
    expect(entries.first.text, 'TURN candidate failed');
    expect(entries.last.text, 'Воркеры ToTS 50/50 · VK Workspace 25 · MAX 25');
  });

  test('ToTS summary shows core traffic, tunnel MTU and ready streams', () {
    final entries = digestLogs([
      '[CORE] INFO tots_android::workers: worker connected worker=1 provider="max"',
      '[CORE] INFO tots_android::workers: worker connected worker=2 provider="max"',
      '[VPN] ToTS TUN connected; IP=10.0.0.1 MTU=1200',
      '[CORE] INFO tots_android::workers: ToTS status '
          'tun_rx_mb=2.25 tun_tx_mb=1.5 workers=2 workers_target=3 workers_max=2',
    ]);
    expect(entries.map((entry) => entry.text), [
      'Потоки готовы: 2 · MAX',
      'ToTS TUN MTU=1200',
      'Воркеры ToTS 2/3 · трафик ядра: ↓ 2.25 / ↑ 1.50 МБ · MAX 2',
    ]);
    expect(entries.first.level, DigestLevel.ok);
  });

  test('ToTS groups interleaved worker failures by provider and reason', () {
    const prefix = '[CORE] 2026-12-13T11:47:57Z';
    final lines = [
      for (var i = 0; i < 20; i++) ...[
        '$prefix INFO tots_android::workers: worker connecting '
            'worker=$i provider="max" attempt=31',
        '$prefix WARN tots_android::workers: worker connection failed '
            'worker=$i provider="max" error=TURN Allocate failed with error 486',
        '$prefix WARN tots_android::workers: worker connection failed '
            'worker=$i provider="vk-workspace" error=TURN Allocate failed with error 486',
        '$prefix WARN tots_android::workers: worker connection failed '
            'worker=$i provider="max" error=connection timed out',
      ],
      '$prefix INFO tots_android::workers: ToTS status '
          'workers_vk_workspace=89 workers_target=100 workers=89',
    ];
    expect(_texts(lines), [
      'ToTS · MAX: достигнут лимит подключений TURN (486) ×20',
      'ToTS · VK Workspace: достигнут лимит подключений TURN (486) ×20',
      'ToTS · MAX: сервер не ответил вовремя ×20',
      'Воркеры ToTS 89/100 · VK Workspace 89',
    ]);
  });

  test('ToTS starts a new group on reconnect and clears obsolete counters', () {
    const failure =
        '[CORE] 2026-12-13T11:47:57Z WARN tots_android::workers: '
        'worker connection failed worker=5 provider="max" error=timeout';
    final lines = _texts([
      failure,
      '[CORE] 2026-12-13T11:47:57Z INFO tots_android::workers: ToTS status workers=89',
      '[VPN] connecting using ToTS',
      failure,
    ]);
    expect(
      lines.where((text) => text.contains('не ответил вовремя')),
      hasLength(2),
    );
    expect(lines.where((text) => text.startsWith('Воркеры ToTS')), isEmpty);
  });

  test('core noise is dropped and a healthy connect becomes a few lines', () {
    final raw = <String>[
      '[VPN] connecting using CSQTT 2.1.9',
      '[CORE] [КЛИЕНТ] Воркеров: 10 (групп: 1, по 10)',
      '[CORE] [VK] Запрос по хешу звонка',
      '[CORE] [STREAM 100] [VKCalls] step1 OK, anonymous_token (290 chars)',
      '[CORE] [STREAM 100] [VKCalls] SUCCESS, TURN urls=2',
      for (var i = 0; i < 9; i++) ...[
        '[CORE] [TURN] Подключение к turn:1.2.3.4:19302',
        '[CORE] [TURN] Аллокация активна: relay 1.2.3.4:5000',
        '[CORE] [СЕССИЯ #${i + 1}] Relay: 1.2.3.4:5000',
        '[CORE] [TURN] ChannelBind активен: канал 0x4000',
        '[CORE] [СЕССИЯ #${i + 1}] [DIRECT] Прямой режим обфускации (Video)',
        '[CORE] [СЕССИЯ #${i + 1}] SRTP: DTLS-SRTP ✓',
        '[CORE] [ВОРКЕР #${i + 1}] Конфиг получен',
        '[CORE] [ВОРКЕР #${i + 1}] [READY] Поток готов ✓',
      ],
      '[CORE] [СТАТИСТИКА] Активных: 9 | Трафик: 0.14 МБ',
      '[CORE] [СТАТИСТИКА] Активных: 9 | Трафик: 1.11 МБ',
    ];
    final t = _texts(raw);
    expect(t, [
      'Подключение: CSQTT 2.1.9',
      'VK: авторизация успешна',
      'Защищённых сессий: 9',
      'Потоки готовы: 9',
      'Сессий: 9, трафик ядра: 1.11 МБ',
    ]);
  });

  test('rejected stream parameters and VK failures are collapsed with a counter', () {
    final raw = [
      for (var i = 0; i < 71; i++)
        '[CORE] [ВОРКЕР #$i] Нефатальная ошибка разбора TUNCONF: превышен лимит потоков, продолжаем ожидание',
      '[CORE] [КРЕД #1] Ошибка: error sending request for url (https://api.vk.me/method/auth.getAnonymToken?v=5.1)',
      '[CORE] [КРЕД #2] Ошибка: error sending request for url (https://api.vk.me/method/auth.getAnonymToken?v=5.1)',
    ];
    final e = digestLogs(raw);
    expect(e.length, 2);
    expect(e[0].level, DigestLevel.error);
    expect(e[0].text, contains('Сервер отклонил параметры потока (×71)'));
    expect(e[0].text, isNot(contains('подождите')));
    expect(e[1].text, 'VK: нет связи (проверьте доступность VK) ×2');
  });

  test(
    'GETCONF retries keep only the latest number, single errors stay plain',
    () {
      final e = digestLogs([
        '[CORE] [GETCONF][RETRY] Нет подтверждения, 1 попыток восстановления',
        '[CORE] [GETCONF][RETRY] Нет подтверждения, 18 попыток восстановления',
        '[BACKEND] Что-то пошло не так: Error: boom',
      ]);
      expect(e[0].text, 'Сервер не подтверждает конфигурацию (попыток: 18)');
      expect(e[1].level, DigestLevel.error);
      expect(e[1].text, 'Что-то пошло не так: Error: boom');
    },
  );

  test('result is short even for thousands of lines', () {
    final raw = [
      for (var i = 0; i < 5000; i++)
        '[CORE] [TURN] Refresh аллокации подтверждён ✓',
      for (var i = 0; i < 200; i++) 'line number $i of unknown format',
    ];
    expect(digestLogs(raw).length, lessThanOrEqualTo(40));
  });

  test('digest carries the time of the latest event', () {
    final e = digestLogs(
      ['[VPN] connecting using CSQTT 2.1.9', '[VPN] timeout'],
      times: ['12:00:01', '12:00:09'],
    );
    expect(e.map((x) => x.time).toList(), ['12:00:01', '12:00:09']);
  });
}
