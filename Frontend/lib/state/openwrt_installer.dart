// SPDX-License-Identifier: Apache-2.0
//
// Установка LaLune backend на OpenWRT по SSH.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;

import '../api/api_client.dart';
import '../api/release_updates.dart';
import '../utils/keep_awake.dart';
import '../utils/log_exporter.dart';

class OpenWrtInstallResult {
  final bool ok;
  final String message;
  final String log;

  const OpenWrtInstallResult({
    required this.ok,
    required this.message,
    this.log = '',
  });
}

class OpenWrtInstaller {
  /// Каталог релиза; конкретный файл (`lalune-openwrt-backend[-<abi>]`)
  /// скрипт выбирает на роутере по DISTRIB_ARCH.
  static const backendBaseUrl =
      'https://github.com/Endlad2/LaLune/releases/latest/download';

  static const _shellProbe = r'''
if [ -x /opt/bin/opkg ]; then
  printf '%s\n' LALUNE_ENTWARE
elif [ -d /etc/ndm ]; then
  printf '%s\n' LALUNE_KEENETIC_NO_ENTWARE
elif [ -r /etc/openwrt_release ]; then
  printf '%s\n' LALUNE_OPENWRT
fi
''';

  static String? routerEnvironment(String output) {
    final lines = output.split('\n').map((line) => line.trim()).toSet();
    for (final marker in const [
      'LALUNE_ENTWARE',
      'LALUNE_KEENETIC_NO_ENTWARE',
      'LALUNE_OPENWRT',
    ]) {
      if (lines.contains(marker)) return marker;
    }
    return null;
  }

  /// Dropbear отвергает слишком длинную exec-команду ("String too long"), а скрипт установки
  /// больше этого лимита. Поэтому сначала кладём его на роутер файлом, потом запускаем коротко.
  static Future<SSHRunResult> _runScript(
    SSHClient client,
    String script, {
    bool preuploaded = false,
  }) async {
    final upload = await client.execute('cat > /tmp/lalune-install.sh');
    upload.stdin.add(Uint8List.fromList(utf8.encode(script)));
    await upload.stdin.close();
    await upload.done;
    // Убеждаемся, что скрипт дошёл целиком (иначе sh выполнит обрезанный файл молча).
    final expected = utf8.encode(script).length;
    final got = utf8
        .decode(await client.run('wc -c < /tmp/lalune-install.sh'),
            allowMalformed: true)
        .trim();
    if (got != '$expected') {
      throw StateError('скрипт передан не полностью ($got из $expected байт)');
    }
    final prefix = preuploaded ? 'LALUNE_PREUPLOADED=1 ' : '';
    return client.runWithResult('${prefix}sh /tmp/lalune-install.sh');
  }

  static Future<Uint8List?> _loadAsset(String path) async {
    try {
      final data = await rootBundle.load(path);
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (_) {
      return null;
    }
  }

  /// Загружает файл на роутер порциями (`cat >>`) с sync и сбросом кэша: роутеры с 64 МБ ОЗУ
  /// не переживают один длинный поток. Если файл нужного размера уже лежит — пропускает.
  /// Возвращает текст ошибки или null при успехе.
  static Future<String?> _pushFile(
    SSHClient client,
    Uint8List bytes,
    String target,
    String label,
    void Function(String message)? onProgress,
    void Function(String stage) setStage,
  ) async {
    final existing = utf8
        .decode(await client.run('wc -c < "$target" 2>/dev/null || echo 0'),
            allowMalformed: true)
        .trim();
    if (existing == '${bytes.length}') {
      onProgress?.call('$label на роутере уже актуально, загрузка не нужна');
      await client.run('chmod 755 "$target"');
      return null;
    }
    await client.run('rm -f "$target.part"');
    const chunk = 128 * 1024;
    var chunkIndex = 0;
    for (var offset = 0; offset < bytes.length; offset += chunk) {
      final end = offset + chunk < bytes.length ? offset + chunk : bytes.length;
      final session = await client.execute('cat >> "$target.part"');
      session.stdin.add(Uint8List.sublistView(bytes, offset, end));
      await session.stdin.close();
      await session.done;
      chunkIndex++;
      final percent = end * 100 ~/ bytes.length;
      setStage('передача: $label ($percent%)');
      if (chunkIndex % 8 == 0) {
        await client.run('sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null; true');
        onProgress?.call('Передача на роутер: $label, $percent%');
      }
    }
    await client.run('sync');
    final size = utf8
        .decode(await client.run('wc -c < "$target.part"'), allowMalformed: true)
        .trim();
    if (size != '${bytes.length}') {
      return 'Файл ($label) передан не полностью ($size из ${bytes.length} байт). '
          'Проверьте свободное место на роутере (df -h /overlay) и повторите.';
    }
    await client.run('chmod 755 "$target.part"; mv -f "$target.part" "$target"');
    return null;
  }
  /// Код выхода скрипта: роутер не смог скачать backend, нужна загрузка с телефона.
  static const needUploadExitCode = 28;

  /// Backend для [abi]: сначала скачиваем на телефоне, иначе берём встроенную копию.
  static Future<Uint8List?> _obtainBackend(
    String abi,
    void Function(String message)? onProgress, {
    String baseUrl = backendBaseUrl,
  }) async {
    final name =
        abi == 'aarch64' ? 'lalune-openwrt-backend' : 'lalune-openwrt-backend-$abi';
    return _obtainReleaseAsset(name, onProgress, baseUrl: baseUrl);
  }

  static Future<Uint8List?> _obtainReleaseAsset(
    String name,
    void Function(String message)? onProgress, {
    String baseUrl = backendBaseUrl,
  }) async {
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      try {
        final request = await client.getUrl(Uri.parse('$baseUrl/$name'));
        final response = await request.close().timeout(const Duration(seconds: 60));
        if (response.statusCode == 200) {
          final builder = BytesBuilder(copy: false);
          await for (final chunk in response.timeout(const Duration(seconds: 60))) {
            builder.add(chunk);
          }
          final data = builder.takeBytes();
          if (data.length > 1000000) return data;
        }
      } finally {
        client.close(force: true);
      }
    } catch (_) {}
    try {
      onProgress?.call('GitHub недоступен с телефона, беру встроенную копию...');
      final data = await rootBundle.load('assets/openwrt/$name');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (_) {
      return null;
    }
  }

  /// Готовый скрипт установки (используется и в тестах).
  static String installScript({
    bool keenetic = false,
    String baseUrl = backendBaseUrl,
  }) => _installScript
      .replaceAll('__BACKEND_BASE__', baseUrl)
      .replaceAll('__KEENETIC__', keenetic ? '1' : '0');

  static Future<String> _keeneticReleaseBaseUrl() async {
    final client = http.Client();
    try {
      final result = await ReleaseUpdates(
        client,
        installedTag: '0.0.0',
        includePreviews: previewUpdates,
        acceptAssets: (assets) =>
            assets.containsKey('lalune-openwrt-backend') &&
            assets.containsKey('lalune-openwrt-backend-ramips') &&
            assets.containsKey('lalune-openwrt-backend-armv7'),
      ).check().timeout(const Duration(seconds: 20));
      final tag = result.update?.tag;
      if (tag == null) {
        throw StateError('В $releaseRepository не найден релиз с пакетами Keenetic.');
      }
      return Uri.https('github.com', '/$releaseRepository/releases/download/$tag')
          .toString();
    } finally {
      client.close();
    }
  }

  static const _algorithms = SSHAlgorithms(
    kex: [
      SSHKexType.x25519Rfc,
      SSHKexType.x25519,
      SSHKexType.nistp521,
      SSHKexType.nistp384,
      SSHKexType.nistp256,
      SSHKexType.dhGexSha256,
      SSHKexType.dh14Sha256,
      // Старые Dropbear/OpenWRT могут предлагать только SHA-1 KEX.
      SSHKexType.dh14Sha1,
      SSHKexType.dhGexSha1,
      SSHKexType.dh1Sha1,
    ],
    hostkey: [
      SSHHostkeyType.ed25519,
      SSHHostkeyType.rsaSha512,
      SSHHostkeyType.rsaSha256,
      SSHHostkeyType.ecdsa521,
      SSHHostkeyType.ecdsa384,
      SSHHostkeyType.ecdsa256,
      SSHHostkeyType.rsaSha1,
    ],
    cipher: [
      SSHCipherType.aes256gcm,
      SSHCipherType.aes128gcm,
      SSHCipherType.chacha20poly1305,
      SSHCipherType.aes256ctr,
      SSHCipherType.aes128ctr,
      // Только как fallback для старых роутеров.
      SSHCipherType.aes256cbc,
      SSHCipherType.aes128cbc,
    ],
  );
  static Future<String> _collectRouterDiagnostics(SSHClient client) async {
    final buf = StringBuffer();
    buf.writeln('=== ROUTER DIAGNOSTICS ===');
    final cmds = <(String, String)>[
      ('uname & release', 'uname -a; cat /etc/openwrt_release 2>/dev/null'),
      ('memory & disk', 'free -m 2>/dev/null || free 2>/dev/null; df -h 2>/dev/null'),
      ('lalune files', r'ls -la "$HOME/la-lune" "$HOME/.la-lune" /usr/lib/lalune-run /etc/init.d/lalune 2>&1'),
      ('processes', 'ps w 2>/dev/null || ps 2>/dev/null'),
      ('listening sockets', 'netstat -tulnp 2>/dev/null || ss -tulnp 2>/dev/null || true'),
      ('tun & network', 'ls -la /dev/net/tun 2>&1; ip -4 addr show 2>&1; ip -4 route show 2>&1; ip -4 rule show 2>&1'),
      ('firewall & dns', 'iptables --version 2>&1 || true; nft --version 2>&1 || true; nft list tables 2>&1 | head -n 12; nft list table ip lalune_nat 2>&1 | head -n 20; nft list table ip lalune_mangle 2>&1 | head -n 30; cat /etc/resolv.conf 2>&1 || true'),
      ('pkg log', 'tail -n 120 /tmp/lalune-pkg.log 2>/dev/null || true'),
      ('manager log', r'tail -n 200 "$HOME/.la-lune/LaLuneManager.log" 2>/dev/null || true'),
      ('logread', "logread 2>/dev/null | grep -iE 'lalune|csqtt|oom|kill|tun|dropbear|procd' | tail -n 80 || true"),
      ('dmesg', "dmesg 2>/dev/null | grep -iE 'killed process|out of memory|oom|tun|segfault' | tail -n 30 || true"),
    ];
    for (final (label, cmd) in cmds) {
      buf.writeln('--- [$label] ---');
      try {
        final out = await client.run(cmd).timeout(const Duration(seconds: 8));
        final text = utf8.decode(out, allowMalformed: true).trim();
        buf.writeln(text.isEmpty ? '(empty)' : text);
      } catch (e) {
        buf.writeln('(command failed: $e)');
      }
    }
    return buf.toString();
  }

  
  static Future<OpenWrtInstallResult> install({
    required String host,
    int port = 22,
    required String username,
    required String password,
    String leanCore = 'csqttr-client',
    void Function(String message)? onProgress,
  }) async {
    if (!const ['csqttr-client', 'rovs-client'].contains(leanCore)) {
      throw ArgumentError.value(leanCore, 'leanCore');
    }
    SSHClient? client;
    var stage = 'подключение к SSH';
    final trace = StringBuffer();
    void logTrace(String msg) {
      trace.writeln('[${DateTime.now().toIso8601String()}] $msg');
    }
    logTrace('=== LaLune OpenWRT Install ===');
    logTrace('Host: $host:$port, User: $username, Client OS: ${Platform.operatingSystem} (${Platform.operatingSystemVersion})');
    logTrace('Backend URL: $backendBaseUrl');

    Future<String> buildAndSaveLog({
      String stdout = '',
      String stderr = '',
      String diag = '',
    }) async {
      final full = StringBuffer();
      full.writeln(trace.toString().trimRight());
      if (stdout.trim().isNotEmpty) {
        full.writeln('\n=== SCRIPT STDOUT ===\n${stdout.trimRight()}');
      }
      if (stderr.trim().isNotEmpty) {
        full.writeln('\n=== SCRIPT STDERR ===\n${stderr.trimRight()}');
      }
      if (diag.trim().isNotEmpty) {
        full.writeln('\n$diag');
      }
      final resultStr = full.toString();
      await OpenWrtDiagnosticStore.save(resultStr);
      return resultStr;
    }
    await setKeepScreenOn(true);
    try {
      onProgress?.call('Подключение к SSH $host:$port...');
      final socket = await SSHSocket.connect(
        host,
        port,
        timeout: const Duration(seconds: 5),
      );
      client = SSHClient(
        socket,
        username: username,
        onPasswordRequest: () => password,
        algorithms: _algorithms,
        handshakeTimeout: const Duration(seconds: 12),
        authTimeout: const Duration(seconds: 12),
      );
      await client.authenticated;
      logTrace('SSH connected & authenticated');

      stage = 'проверка среды роутера';
      final sshVersion = client.remoteVersion ?? '';
      logTrace('SSH server: $sshVersion');
      String? environment;
      try {
        final result = await client
            .runWithResult(_shellProbe)
            .timeout(const Duration(seconds: 8));
        environment = routerEnvironment(utf8.decode(
          result.stdout,
          allowMalformed: true,
        ));
      } catch (error) {
        logTrace('Shell probe failed: ${error.runtimeType}');
      }
      logTrace('Router environment: ${environment ?? "unknown"}');
      if (environment == null || environment == 'LALUNE_KEENETIC_NO_ENTWARE') {
        final keenetic = environment == 'LALUNE_KEENETIC_NO_ENTWARE' ||
            (port == 22 && sshVersion.trim() == 'SSH-2.0-server');
        final error = keenetic
            ? 'Открыта консоль KeeneticOS или отсутствует Entware. Для установки '
                'LaLune нужен SSH Entware (обычно root, порт 222). Сам компонент '
                'OPKG не устанавливает Entware. Если штатная ОС не показывает '
                'совместимый накопитель Entware, этот способ установки недоступен.'
            : 'Не удалось подтвердить OpenWrt или Entware через SSH. Проверьте, '
                'что выбран порт SSH с доступом к командной оболочке роутера.';
        logTrace(error);
        return OpenWrtInstallResult(
          ok: false,
          message: error,
          log: await buildAndSaveLog(),
        );
      }

      final keenetic = environment == 'LALUNE_ENTWARE';
      stage = 'выбор пакета роутера';
      final baseUrl = keenetic ? await _keeneticReleaseBaseUrl() : backendBaseUrl;
      logTrace('Router package URL: $baseUrl');

      // Bundle the architecture-independent LuCI panel with the app so the
      // router does not need direct GitHub access to install the web UI.
      final luciPanel = environment == 'LALUNE_OPENWRT'
          ? await _loadAsset('assets/openwrt/luci-app-lalune.tar.gz')
          : null;
      if (luciPanel != null) {
        stage = 'загрузка LuCI панели';
        onProgress?.call('Передаю LuCI-панель на роутер...');
        await client.run('rm -f /tmp/luci-app-lalune.tar.gz /tmp/luci-app-lalune.tar.gz.part');
        void setPanelStage(String value) { stage = value; }
        final panelError = await _pushFile(
          client, luciPanel, '/tmp/luci-app-lalune.tar.gz',
          'LuCI-панель', onProgress, setPanelStage,
        );
        if (panelError != null) {
          final diag = await _collectRouterDiagnostics(client);
          final fullLog = await buildAndSaveLog(diag: '$panelError\n$diag');
          return OpenWrtInstallResult(ok: false, message: panelError, log: fullLog);
        }
        logTrace('LuCI panel archive uploaded (${luciPanel.length} bytes)');
      } else if (environment == 'LALUNE_OPENWRT') {
        logTrace('LuCI panel asset missing in this app build; router will try the release download');
      }

      // Освобождаем ОЗУ до запуска скрипта: запущенный старый backend с ядром (до 30 воркеров)
      // съедает почти всю память, и OOM-killer убивает уже сам скрипт установки.
      stage = 'остановка старого backend';
      onProgress?.call('Освобождаю память на роутере...');
      if (!keenetic) try {
        await client.run('/etc/init.d/lalune stop >/dev/null 2>&1; '
            'killall lalune-openwrt-backend >/dev/null 2>&1; '
            'killall csqtt-client csqttr-client rovs-client >/dev/null 2>&1; sleep 2; '
            'echo 3 > /proc/sys/vm/drop_caches 2>/dev/null; true');
      } catch (_) {}
      if (!keenetic) logTrace('Old backend stopped & caches dropped');

      stage = 'выполнение скрипта установки';
      onProgress?.call('Установка backend и зависимостей...');
      final script = installScript(keenetic: keenetic, baseUrl: baseUrl);
      var result = await _runScript(client, script);
      var stdout = utf8.decode(result.stdout, allowMalformed: true);
      var stderr = utf8.decode(result.stderr, allowMalformed: true);
      var combined =
          [stdout.trim(), stderr.trim()].where((s) => s.isNotEmpty).join('\n');
      logTrace('Install script finished: exitCode=${result.exitCode}, stdoutLen=${stdout.length}, stderrLen=${stderr.length}');

      // Роутер не смог скачать backend (GitHub недоступен) или у него мало памяти: тогда
      // загружаем файлы с телефона (из приложения) по SSH.
      if (result.exitCode == needUploadExitCode) {
        final abi = RegExp(r'LALUNE_NEED_UPLOAD abi=(\S+)')
            .firstMatch(stderr)
            ?.group(1);
        final lean = stderr.contains('lean=1');
        logTrace('Upload fallback requested: abi=$abi, lean=$lean');
        if (abi == null) {
          logTrace('ABI detection failed');
          final diag = await _collectRouterDiagnostics(client);
          final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: diag);
          return OpenWrtInstallResult(
            ok: false,
            message: 'Роутер не скачал backend, архитектура не определена',
            log: fullLog, // ombined,
          );
        }
        stage = 'подготовка роутера к загрузке';
        final home = utf8
            .decode((await client.run(r'echo "$HOME"')), allowMalformed: true)
            .trim();
        final dir = keenetic ? '/opt/bin' : '${home.isEmpty ? '/root' : home}/la-lune';
        await client.run('mkdir -p "$dir"');
        final target = keenetic ? '$dir/lalune-backend' : '$dir/lalune-openwrt-backend';
        void setStage(String s) => stage = s;

        if (lean) {
          // Лёгкая сборка для роутеров с малой памятью/флешем: backend без вшитых ядер
          // (~6,5 МБ) + одно ядро (~10,6 МБ) отдельным файлом. Вместе с вшитыми ядрами
          // (19,5 МБ) такой роутер не вмещает ни backend, ни распакованное ядро.
          onProgress?.call('Роутер с малой памятью: загружаю лёгкую сборку...');
          final leanBackend =
              await _loadAsset('assets/openwrt/lalune-openwrt-backend-$abi-lean') ??
              await _obtainReleaseAsset('lalune-openwrt-backend-$abi-lean', onProgress);
          final leanCoreBytes = await _loadAsset('assets/openwrt/$leanCore-$abi') ??
              await _obtainReleaseAsset('$leanCore-$abi', onProgress);
          if (leanBackend == null || leanCoreBytes == null) {
            logTrace('Lean assets missing for abi=$abi');
            final diag = await _collectRouterDiagnostics(client);
            final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: diag);
            return OpenWrtInstallResult(
              ok: false,
              message: 'Роутеру ($abi) не хватает памяти для полной сборки, а лёгкой '
                  'сборки для него в приложении нет.',
              log: fullLog,
            );
          }
          // Освобождаем флеш: старый полный backend занимает ~20 МБ из 23.
          await client.run('rm -f "$target" "$target.part" '
              '/usr/lib/lalune-run/*.part 2>/dev/null; '
              'mkdir -p /usr/lib/lalune-run && chmod 755 /usr/lib/lalune-run; sync');
          final coreError = await _pushFile(client, leanCoreBytes,
              '/usr/lib/lalune-run/$leanCore', 'ядро $leanCore', onProgress, setStage);
          if (coreError != null) {
logTrace('Lean core upload failed: $coreError');
            final diag = await _collectRouterDiagnostics(client);
final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: diag);
            return OpenWrtInstallResult(
                ok: false, message: coreError, log: fullLog);
          }
          final backendError = await _pushFile(
              client, leanBackend, target, 'backend', onProgress, setStage);
          if (backendError != null) {
logTrace('Lean backend upload failed: $backendError');
final diag = await _collectRouterDiagnostics(client);
final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: diag);
            return OpenWrtInstallResult(
                ok: false, message: backendError, log: fullLog);
          }
        } else {
          onProgress?.call('Роутер не достучался до GitHub. Загружаю backend с телефона...');
          final bytes = await _obtainBackend(abi, onProgress, baseUrl: baseUrl);
          if (bytes == null) {
logTrace('Full backend asset missing for abi=$abi');
final diag = await _collectRouterDiagnostics(client);
final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: diag);
            return OpenWrtInstallResult(
              ok: false,
              message:
                  'Роутер не может скачать backend, а телефон не смог получить файл для $abi. '
                  'Подключите телефон к сети, где доступен GitHub (VPN/другая сеть), и повторите.',
              log: fullLog,
            );
          }
          final error = await _pushFile(
              client, bytes, target, 'backend', onProgress, setStage);
          if (error != null) {
logTrace('Full backend upload failed: $error');
final diag = await _collectRouterDiagnostics(client);
final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: diag);
            return OpenWrtInstallResult(ok: false, message: error, log: fullLog);
          }
        }        stage = 'запуск backend после загрузки';
        onProgress?.call('Установка backend и зависимостей...');
        result = await _runScript(client, script, preuploaded: true);
        stdout = utf8.decode(result.stdout, allowMalformed: true);
        stderr = utf8.decode(result.stderr, allowMalformed: true);
        combined = [combined, stdout.trim(), stderr.trim()]
            .where((s) => s.isNotEmpty)
            .join('\n');
        logTrace('Re-run script finished: exitCode=${result.exitCode}, stdoutLen=${stdout.length}, stderrLen=${stderr.length}');
      }

      if (result.exitCode != 0 || !stdout.contains('LALUNE_INSTALL_OK')) {
        // Диагностика: код выхода и последние сообщения ядра (OOM-killer и т. п.).
        var extra = 'код выхода: ${result.exitCode}';
        try {
          final k = utf8
              .decode(
                  await client.run(
                      'dmesg 2>/dev/null | grep -iE "killed process|out of memory" | tail -n 3; '
                      'free 2>/dev/null | sed -n 2p'),
                  allowMalformed: true)
              .trim();
          if (k.isNotEmpty) extra += '\n$k';
        } catch (_) {}
        final diag = await _collectRouterDiagnostics(client);
        final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: '$extra\n$diag');
        return OpenWrtInstallResult(
          ok: false,
          message: 'Установка по SSH завершилась с ошибкой',
          log:fullLog, //  [combined, extra].where((s) => s.isNotEmpty).join('\n'),
        );
      }

      onProgress?.call('Проверка LaLune API на $host:1062...');
      for (var attempt = 0; attempt < 12; attempt++) {
        final ping = await ApiClient.pingHost(
          host,
          timeout: const Duration(seconds: 2),
        );
        if (ping != null &&
            ping['ok'] == true &&
            (ping['platform'] ?? '').toString().toLowerCase() == 'openwrt') {
        logTrace('Ping #$attempt OK: $ping');
        final diag = await _collectRouterDiagnostics(client);
        final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: diag);
          return OpenWrtInstallResult(
            ok: true,
            message: 'Установлено. Теперь выполните соединение с роутером.',
            log: fullLog,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      logTrace('API did not respond on $host:1062 after ping attempts');
      final diag = await _collectRouterDiagnostics(client);
      final fullLog = await buildAndSaveLog(stdout: stdout, stderr: stderr, diag: diag);
      
      return OpenWrtInstallResult(
        ok: false,
        message:
            'Файлы установлены, но API на $host:1062 не ответил. Проверьте лог backend.',
        log: fullLog,
      );
    } catch (e, st) {
      logTrace('Exception at stage "$stage": $e\n$st');
      var diag = '';
      if (client != null) {
        try {
          diag = await _collectRouterDiagnostics(client);
        } catch (diagErr) {
          diag = 'diagnostics failed: $diagErr';
        }
      }
      final fullLog = await buildAndSaveLog(diag: diag);
      return OpenWrtInstallResult(
        ok: false,
        message: 'Не удалось установить OpenWRT backend на шаге «$stage»: $e',
        log: fullLog,
      );
    } finally {
      await setKeepScreenOn(false);
      if (client != null) {
        try {
          await client.close();
        } catch (_) {}
      }
    }
  }

  static const _installScript = r'''
set -eu

IS_KEENETIC=__KEENETIC__
if [ "$IS_KEENETIC" = 1 ] && [ ! -x /opt/bin/opkg ]; then
  echo 'Entware is required on KeeneticOS (/opt/bin/opkg)' >&2
  exit 25
fi

BACKEND_BASE="__BACKEND_BASE__"
BACKEND_URL=""
LUCI_APP_URL="$BACKEND_BASE/luci-app-lalune.tar.gz"
LUCI_APP_ARCHIVE="/tmp/luci-app-lalune.tar.gz"

if [ "$IS_KEENETIC" = "1" ]; then
  export PATH="/opt/sbin:/opt/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"
  INSTALL_DIR="/opt/bin"
  DATA_DIR="/opt/etc/lalune"
  BACKEND_PATH="$INSTALL_DIR/lalune-backend"
  PID_FILE="/opt/var/run/lalune.pid"
  LOG_FILE="/opt/var/log/lalune.log"
else
  INSTALL_DIR="$HOME/la-lune"
  DATA_DIR="$HOME/.la-lune"
  BACKEND_PATH="$INSTALL_DIR/lalune-openwrt-backend"
  PID_FILE="$DATA_DIR/backend.pid"
  LOG_FILE="$DATA_DIR/LaLuneManager.log"
fi

log() { printf '[lalune-install] %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

# Сборка backend выбирается по архитектуре пакетов OpenWrt (DISTRIB_ARCH):
# один статический musl-бинарник на архитектуру, а не на SoC.
lalune_abi() {
  case "${1:-}" in
    aarch64_*) echo aarch64 ;;
    x86_64) echo x86_64 ;;
    i386_pentium-mmx) return 1 ;;
    i386_*) echo i386 ;;
    mipsel_mips32|mips_mips32) return 1 ;;
    mipsel_*) echo ramips ;;
    mips_*) echo mips ;;
    arm_cortex-a5*|arm_cortex-a7*|arm_cortex-a8*|arm_cortex-a9*|arm_cortex-a15*|arm_cortex-a17*|arm_cortex-a53*|arm_cortex-a72*|arm_neoverse*) echo armv7 ;;
    arm_*) echo armv5 ;;
    *) return 1 ;;
  esac
}

unset DISTRIB_TARGET DISTRIB_ARCH
[ -r /etc/openwrt_release ] && . /etc/openwrt_release
arch="$(uname -m 2>/dev/null || true)"
abi=""
[ -n "${DISTRIB_ARCH:-}" ] && abi="$(lalune_abi "$DISTRIB_ARCH" || true)"
if [ -z "$abi" ]; then
  case "$arch" in
    aarch64|arm64) abi=aarch64 ;;
    x86_64) abi=x86_64 ;;
    i386|i486|i586|i686) abi=i386 ;;
    armv7*|armv8l) abi=armv7 ;;
    armv5*|armv6*) abi=armv5 ;;
  esac
fi
if [ -z "$abi" ]; then
  echo "Unsupported router architecture: uname=$arch, OpenWrt=${DISTRIB_TARGET:-?} (${DISTRIB_ARCH:-?}). Supported: aarch64, x86_64, i386 (SSE2), mips/mipsel, arm." >&2
  exit 21
fi
case "$abi" in
  aarch64) BACKEND_URL="$BACKEND_BASE/lalune-openwrt-backend" ;;
  *) BACKEND_URL="$BACKEND_BASE/lalune-openwrt-backend-$abi" ;;
esac
log "router: ${DISTRIB_TARGET:-?} (${DISTRIB_ARCH:-$arch}) -> build $abi"

if have id && [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
  echo 'OpenWRT backend must be installed as root' >&2
  exit 20
fi

mkdir -p "$INSTALL_DIR" "$DATA_DIR"

PKG_LOG="${TMPDIR:-/tmp}/lalune-pkg.log"
PKG_UPDATED=0

# Ставит пакеты и сохраняет вывод менеджера в $PKG_LOG, чтобы при ошибке было видно причину
# (нет интернета/DNS, пакета нет в фиде, конфликт ip-tiny и т.д.).
install_packages() {
  if [ "$IS_KEENETIC" = "1" ]; then
    if have /opt/bin/opkg; then
      if [ "$PKG_UPDATED" = 0 ]; then /opt/bin/opkg update >"$PKG_LOG" 2>&1 || true; PKG_UPDATED=1; fi
      /opt/bin/opkg install "$@" >>"$PKG_LOG" 2>&1
    elif have opkg; then
      if [ "$PKG_UPDATED" = 0 ]; then opkg update >"$PKG_LOG" 2>&1 || true; PKG_UPDATED=1; fi
      opkg install "$@" >>"$PKG_LOG" 2>&1
    fi
  elif have apk; then
    if [ "$PKG_UPDATED" = 0 ]; then apk update >"$PKG_LOG" 2>&1 || true; PKG_UPDATED=1; fi
    apk add "$@" >>"$PKG_LOG" 2>&1
  elif have opkg; then
    if [ "$PKG_UPDATED" = 0 ]; then opkg update >"$PKG_LOG" 2>&1 || true; PKG_UPDATED=1; fi
    opkg install "$@" >>"$PKG_LOG" 2>&1
  else
    echo 'no package manager (apk/opkg)' >"$PKG_LOG"
    return 1
  fi
}

pkg_error_tail() {
  [ -s "$PKG_LOG" ] && tail -n 6 "$PKG_LOG" | sed 's/^/  pkg: /' >&2
  return 0
}

ensure_downloader() {
  if have uclient-fetch || have wget || have curl; then
    return 0
  fi
  log 'download utility missing; installing wget/CA certificates'
  install_packages ca-bundle ca-certificates || true
  install_packages wget-ssl || install_packages wget || true
  have uclient-fetch || have wget || have curl
}

download() {
  url="$1"
  dest="$2"
  tmp="$dest.part"
  rm -f "$tmp"
  if ! (
    if have uclient-fetch; then
      uclient-fetch -q -O "$tmp" "$url"
    elif have wget; then
      wget -q -O "$tmp" "$url"
    elif have curl; then
      curl -fL --retry 3 --connect-timeout 20 --max-time 300 -o "$tmp" "$url"
    else
      exit 1
    fi
  ) || [ ! -s "$tmp" ]; then
    rm -f "$tmp"
    echo "Download failed: $url" >&2
    return 1
  fi
  mv -f "$tmp" "$dest"
}

ensure_downloader || {
  echo 'Could not install/find curl, wget or uclient-fetch' >&2
  exit 22
}

# Для policy routing нужен полный iproute2 на обеих архитектурах.
have_route_ip() {
  have ip && { ip -N -4 rule show >/dev/null 2>&1 || ip -4 rule show >/dev/null 2>&1; }
}

if ! have_route_ip; then
  log 'ip utility missing; trying to install ip-full'
  if ! install_packages ip-full; then
    # ip-tiny/busybox-ip конфликтуют с ip-full: убираем и пробуем снова.
    if have opkg && opkg list-installed 2>/dev/null | grep -q '^ip-tiny '; then
      log 'removing ip-tiny (conflicts with ip-full)'
      opkg remove ip-tiny >>"$PKG_LOG" 2>&1 || true
    fi
    install_packages ip-full || true
  fi
fi
if ! have_route_ip; then
  {
    echo 'A compatible ip utility is required for VPN routes (ip-full)'
    echo 'Не удалось установить ip-full: проверьте, что роутер выходит в интернет и DNS работает'
    echo '(на роутере: opkg update && opkg install ip-full), затем повторите установку.'
  } >&2
  {
    echo "ip: $(command -v ip 2>/dev/null || echo 'не найден')"
    ip -4 rule show 2>&1 | head -n 2 | sed 's/^/  ip: /'
  } >&2
  pkg_error_tail
  exit 24
fi

if [ "$IS_KEENETIC" = "1" ]; then
  log 'KeeneticOS (Entware) environment detected'
  install_packages ip-full iptables curl ca-certificates ca-bundle || true
  log 'Keenetic Web UI will be available at http://<router-ip>:1062/panel'
else
  # firewall4 pulls in nftables-json and the matching kernel NAT modules.
  install_packages firewall4 rpcd luci-light uclient-fetch jsonfilter || {
    echo 'Could not install nftables/NAT/LuCI dependencies; check package feeds and kernel-matched kmods' >&2
    pkg_error_tail
    exit 27
  }
  /etc/init.d/firewall enable >/dev/null 2>&1 || true
  /etc/init.d/firewall reload >/dev/null 2>&1 || /etc/init.d/firewall restart >/dev/null 2>&1 || true
  have nft || { echo 'nftables package installed but nft command is missing' >&2; exit 27; }
  nft list tables >/dev/null 2>&1 || { echo 'nft cannot access netfilter; check kmod-nft-core/kmod-nft-nat' >&2; exit 27; }

  # Probe the running kernel's masquerade support before any VPN route is enabled.
  nft delete table ip lalune_probe >/dev/null 2>&1 || true
  if ! nft -f - <<'NFT'
table ip lalune_probe {
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    oifname "lo" masquerade
  }
}
NFT
  then
    nft delete table ip lalune_probe >/dev/null 2>&1 || true
    echo 'Kernel nft masquerade is unavailable; install kmod-nf-nat and kmod-nft-nat matching the running kernel' >&2
    exit 27
  fi
  nft delete table ip lalune_probe >/dev/null 2>&1 || true

  # Install LuCI files as another authenticated frontend to the existing API.
  if [ ! -s "$LUCI_APP_ARCHIVE" ]; then
    download "$LUCI_APP_URL" "$LUCI_APP_ARCHIVE"
  fi
  tar -tzf "$LUCI_APP_ARCHIVE" >/dev/null 2>&1 || { echo 'luci-app-lalune archive is invalid' >&2; exit 27; }
  tar -xzf "$LUCI_APP_ARCHIVE" -C /
  chmod 755 /usr/libexec/rpcd/lalune
  /etc/init.d/rpcd restart >/dev/null 2>&1 || true
  /etc/init.d/uhttpd enable >/dev/null 2>&1 || true
  /etc/init.d/uhttpd restart >/dev/null 2>&1 || true
  log 'LuCI panel installed: Services -> LaLune VPN'
fi

if [ ! -c /dev/net/tun ]; then
  log '/dev/net/tun missing; trying to install/load kmod-tun'
  install_packages kmod-tun || true
  have modprobe && modprobe tun >/dev/null 2>&1 || true
  if [ ! -e /dev/net/tun ] && have mknod; then
    mkdir -p /dev/net
    mknod /dev/net/tun c 10 200 >/dev/null 2>&1 || true
    chmod 600 /dev/net/tun >/dev/null 2>&1 || true
  fi
fi
if [ ! -c /dev/net/tun ]; then
  echo '/dev/net/tun is unavailable; install/enable TUN support on this OpenWRT' >&2
  exit 25
fi

if ! have nohup; then
  log 'nohup missing; trying to install coreutils-nohup'
  install_packages coreutils-nohup || true
fi
if ! have nohup; then
  echo 'nohup is required to keep backend running after SSH disconnect' >&2
  exit 26
fi

# В старых опубликованных backend могла использоваться команда `sudo` даже
# при запуске от root. Не меняем систему: даём только этому процессу shim.
COMPAT_BIN="$INSTALL_DIR/bin"
mkdir -p "$COMPAT_BIN"
cat > "$COMPAT_BIN/sudo" <<'LALUNE_SUDO_SHIM'
#!/bin/sh
exec "$@"
LALUNE_SUDO_SHIM
chmod +x "$COMPAT_BIN/sudo"

# CA bundle нужен для GitHub HTTPS на минимальных OpenWRT образах.
if [ ! -e /etc/ssl/certs/ca-certificates.crt ] && [ ! -e /etc/ssl/cert.pem ]; then
  log 'CA certificates missing; trying to install them'
  install_packages ca-bundle ca-certificates || true
fi

# Роутеры с малой памятью (< 192 МБ): полная сборка (с вшитыми ядрами, ~20 МБ) не поместится,
# ставим лёгкую — файлы заливает приложение с телефона.
mem_kb="$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
LEAN=0
[ "${mem_kb:-0}" -gt 0 ] && [ "${mem_kb:-0}" -lt 196608 ] && LEAN=1
if [ "$IS_KEENETIC" = 0 ] && [ "${LALUNE_PREUPLOADED:-0}" != 1 ] && [ "$LEAN" = 1 ]; then
  log 'low-memory router: need lean build uploaded from the phone'
  echo "LALUNE_NEED_UPLOAD abi=$abi lean=1" >&2
  exit 28
fi
if [ "${LALUNE_PREUPLOADED:-0}" = 1 ] && [ -s "$BACKEND_PATH" ]; then
  log 'using backend uploaded from the phone'
else
  log "downloading LaLune package for $abi"
  if ! download "$BACKEND_URL" "$BACKEND_PATH"; then
    echo "LALUNE_NEED_UPLOAD abi=$abi" >&2
    exit 28
  fi
fi
chmod +x "$BACKEND_PATH"

log 'backend contains bundled CSQTT / CSQTTR / CSQTT 2.1.9 cores'

# Останавливаем предыдущий экземпляр, если он был запущен нашим установщиком.
if [ -f "$PID_FILE" ]; then
  old_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    kill "$old_pid" 2>/dev/null || true
    sleep 1
  fi
  rm -f "$PID_FILE"
fi
# Подхватываем и старую ручную установку, у которой pid-файла могло не быть.
if have killall; then
  killall lalune-openwrt-backend 2>/dev/null || true
  sleep 1
fi

if [ "$IS_KEENETIC" = "1" ]; then
  log 'installing Entware init service /opt/etc/init.d/S99lalune'
  mkdir -p /opt/etc/init.d /opt/var/run /opt/var/log /opt/var/lalune
  cat > /opt/etc/init.d/S99lalune <<LALUNE_KEENETIC_INIT
#!/bin/sh
ENABLED=yes
NAME=lalune-backend
BIN_PATH="$BACKEND_PATH"
PID_FILE="$PID_FILE"
LOG_FILE="$LOG_FILE"
RUN_DIR="/opt/var/lalune"
export PATH="/opt/sbin:/opt/bin:/usr/sbin:/usr/bin:/sbin:/bin:\$PATH"
export HOME="/opt/root"

start() {
  [ "\$ENABLED" = "yes" ] || exit 0
  if [ -f "\$PID_FILE" ] && kill -0 \$(cat "\$PID_FILE") 2>/dev/null; then return 0; fi
  mkdir -p /opt/var/run /opt/var/log /opt/var/lalune /dev/net
  [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200 2>/dev/null || true
  cd "\$RUN_DIR"
  nohup "\$BIN_PATH" >> "\$LOG_FILE" 2>&1 &
  echo \$! > "\$PID_FILE"
}
stop() {
  if [ -f "\$PID_FILE" ]; then
    PID=\$(cat "\$PID_FILE" 2>/dev/null)
    [ -n "\$PID" ] && kill "\$PID" 2>/dev/null || true
    rm -f "\$PID_FILE"
  fi
}
case "\$1" in
  start) start ;;
  stop) stop ;;
  restart) stop; sleep 1; start ;;
  *) "\$BIN_PATH" "\$@" ;;
esac
LALUNE_KEENETIC_INIT
  chmod +x /opt/etc/init.d/S99lalune
  USE_KEENETIC_START=1
elif [ -f /etc/rc.common ] && [ -d /etc/init.d ]; then
  log 'installing autostart service /etc/init.d/lalune'
  cat > /etc/init.d/lalune <<LALUNE_INITD
#!/bin/sh /etc/rc.common
START=95
STOP=10
USE_PROCD=1

start_service() {
  mkdir -p "$DATA_DIR"
  procd_open_instance
  procd_set_param command "$BACKEND_PATH"
  procd_set_param env HOME="$HOME" PATH="$COMPAT_BIN:/usr/sbin:/usr/bin:/sbin:/bin"
  procd_set_param cwd "$INSTALL_DIR"
  procd_set_param respawn 3600 5 0
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}
LALUNE_INITD
  chmod +x /etc/init.d/lalune
  /etc/init.d/lalune enable >/dev/null 2>&1 || true
  USE_PROCD_START=1
fi

log 'starting backend in background'
cd "$INSTALL_DIR"
if [ "${USE_KEENETIC_START:-0}" = 1 ]; then
  /opt/etc/init.d/S99lalune restart >/dev/null 2>&1 || /opt/etc/init.d/S99lalune start >/dev/null 2>&1 || true
  sleep 2
  pid="$(cat "$PID_FILE" 2>/dev/null || pidof lalune-backend 2>/dev/null | awk '{print $1}')"
  [ -n "$pid" ] || pid=0
elif [ "${USE_PROCD_START:-0}" = 1 ]; then
  /etc/init.d/lalune restart >/dev/null 2>&1 || /etc/init.d/lalune start >/dev/null 2>&1 || true
  sleep 2
  pid="$(pidof lalune-openwrt-backend 2>/dev/null | awk '{print $1}')"
  [ -n "$pid" ] || pid=0
else
  PATH="$COMPAT_BIN:$PATH" nohup "$BACKEND_PATH" >>"$LOG_FILE" 2>&1 </dev/null &
  pid=$!
fi
echo "$pid" > "$PID_FILE"
sleep 1

if ! kill -0 "$pid" 2>/dev/null; then
  echo 'Backend exited immediately:' >&2
  tail -n 40 "$LOG_FILE" >&2 2>/dev/null || true
  exit 23
fi

rm -f "$LUCI_APP_ARCHIVE"
printf 'LALUNE_INSTALL_OK pid=%s\n' "$pid"
''';
}
