// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/update_info.dart';

class ReleaseInstall {
  static const _native = MethodChannel('com.lalune/native');

  static Future<String?> preferredAssetName() async {
    final abi = Abi.current();
    if (Platform.isAndroid) return 'LaLune-Android.apk';
    if (Platform.isWindows && abi == Abi.windowsX64) {
      return 'LaLune-Windows.zip';
    }
    if (Platform.isMacOS) {
      if (abi == Abi.macosArm64) return 'LaLune-macOS.zip';
      if (abi == Abi.macosX64) return 'LaLune-macOS-x86_64.zip';
    }
    if (Platform.isLinux && (abi == Abi.linuxX64 || abi == Abi.linuxArm64)) {
      final arm = abi == Abi.linuxArm64;
      final executable = File(Platform.resolvedExecutable);
      if (executable.path == '/usr/lib/lalune/app/LaLune') {
        for (final manager in ['/usr/bin/dpkg-query', '/usr/bin/rpm']) {
          if (!await File(manager).exists()) continue;
          final deb = manager.endsWith('dpkg-query');
          final installed = await Process.run(manager, [
            deb ? '-W' : '-q',
            if (deb) r'-f=${db:Status-Status}',
            'lalune',
          ]);
          if (installed.exitCode != 0 ||
              (deb && installed.stdout.toString().trim() != 'installed')) {
            continue;
          }
          return deb
              ? 'LaLune-linux-${arm ? 'arm64' : 'amd64'}.deb'
              : 'LaLune-linux-${arm ? 'aarch64' : 'x86_64'}.rpm';
        }
        return null;
      }
      return arm ? 'LaLune-Linux-arm64.zip' : 'LaLune-Linux.zip';
    }
    return null;
  }

  static ReleaseAsset? matchingAsset(
    Map<String, ReleaseAsset> assets,
    String name,
  ) {
    final backend = _backendName(name);
    return backend == null || assets.containsKey(backend) ? assets[name] : null;
  }

  static Future<ReleaseAsset?> select(UpdateInfo update) async {
    final name = await preferredAssetName();
    return name == null ? null : matchingAsset(update.assets, name);
  }

  static String? _backendName(String? asset) => switch (asset) {
    'LaLune-Windows.zip' => 'Backend-Windows.zip',
    'LaLune-Linux.zip' => 'Backend-Linux.zip',
    'LaLune-Linux-arm64.zip' => 'Backend-Linux-arm64.zip',
    _ => null,
  };

  static Future<void> install(
    ReleaseAsset asset,
    Map<String, ReleaseAsset> assets,
    void Function(String, double?) progress,
  ) async {
    final cache = await getTemporaryDirectory();
    final work =
        Platform.isAndroid
            ? await Directory(
              '${cache.path}/lalune-updates',
            ).create(recursive: true)
            : cache;
    final dir = await work.createTemp('lalune-release-');
    final client =
        HttpClient()..connectionTimeout = const Duration(seconds: 20);
    var handedOff = false;
    try {
      final frontend = await _download(
        client,
        dir,
        asset,
        'Скачивание приложения',
        progress,
      );
      final backendName = _backendName(asset.name);
      final backend =
          backendName == null
              ? null
              : await _download(
                client,
                dir,
                assets[backendName]!,
                'Скачивание сетевого модуля',
                progress,
              );
      progress('Запуск установки', null);
      if (Platform.isAndroid) {
        await _native.invokeMethod<void>('installUpdate', {
          'path': frontend.path,
        });
      } else if (asset.name.endsWith('.deb') || asset.name.endsWith('.rpm')) {
        final result = await Process.run('/usr/bin/pkexec', [
          if (asset.name.endsWith('.deb')) ...[
            '/usr/bin/apt-get',
            'install',
            '-y',
            '--reinstall',
          ] else ...[
            '/usr/bin/rpm',
            '-U',
            '--replacepkgs',
          ],
          frontend.path,
        ]);
        if (result.exitCode != 0) {
          throw StateError('Менеджер пакетов не установил обновление');
        }
        final script = await _writeHelper(dir, windows: false);
        await Process.start('/bin/bash', [
          script.path,
          '$pid',
          '',
          '',
          '',
          dir.path,
          'package',
          '',
          '',
        ], mode: ProcessStartMode.detached);
        await _stopBackend();
        exit(0);
      } else {
        await _stageDesktop(frontend, backend, dir);
      }
      handedOff = true;
    } finally {
      client.close(force: true);
      if (!handedOff && await dir.exists()) await dir.delete(recursive: true);
    }
  }

  static Future<File> _download(
    HttpClient client,
    Directory dir,
    ReleaseAsset asset,
    String status,
    void Function(String, double?) progress,
  ) async {
    final file = File('${dir.path}/${asset.name}');
    progress(status, 0);
    final request = await client.getUrl(asset.url);
    request.followRedirects = false;
    var response = await request.close().timeout(const Duration(seconds: 30));
    if (response.isRedirect) {
      final location = response.headers.value(HttpHeaders.locationHeader);
      final redirect = location == null ? null : Uri.tryParse(location);
      if (redirect == null ||
          redirect.scheme != 'https' ||
          redirect.host != 'release-assets.githubusercontent.com' ||
          redirect.userInfo.isNotEmpty ||
          redirect.port != 443) {
        throw const FormatException('Недопустимый адрес загрузки');
      }
      await response.drain<void>().timeout(const Duration(seconds: 30));
      final download = await client.getUrl(redirect);
      download.followRedirects = false;
      response = await download.close().timeout(const Duration(seconds: 30));
    }
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('GitHub: HTTP ${response.statusCode}');
    }

    final output = file.openWrite();
    var received = 0;
    try {
      await output.addStream(
        response.timeout(const Duration(seconds: 30)).map((chunk) {
          received += chunk.length;
          if (received > asset.size) {
            throw const FormatException('Размер файла превышает ожидаемый');
          }
          progress(status, received / asset.size);
          return chunk;
        }),
      );
    } finally {
      await output.close();
    }
    progress('Проверка обновления', null);
    if (received != asset.size ||
        (await sha256.bind(file.openRead()).first).toString() != asset.sha256) {
      throw const FormatException('Контрольная сумма обновления не совпала');
    }

    return file;
  }

  static Future<void> _stopBackend() async {
    final client = HttpClient();
    try {
      await (() async {
        final request = await client.post('127.0.0.1', 1062, '/shutdown');
        final response = await request.close();
        await response.drain<void>();
      })().timeout(const Duration(seconds: 3));
    } catch (_) {
      // The local backend may already have stopped.
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _stageDesktop(
    File archive,
    File? backend,
    Directory work,
  ) async {
    final exe = File(Platform.resolvedExecutable);
    final target = Platform.isMacOS ? exe.parent.parent.parent : exe.parent;
    final parent = target.parent;
    final home = Platform.environment[Platform.isWindows ? 'APPDATA' : 'HOME'];
    if (backend != null && (home == null || home.isEmpty)) {
      throw StateError('Не найдена папка данных LaLune');
    }
    if (!Platform.isMacOS &&
        (target.path == parent.path ||
            !await Directory('${target.path}/data/flutter_assets').exists())) {
      throw StateError('Запустите LaLune из отдельной папки приложения');
    }
    final staging = await parent.createTemp('.lalune-update-');
    try {
      if (Platform.isMacOS && !target.path.endsWith('.app')) {
        throw StateError('Запустите LaLune из установленного приложения');
      }
      final extract =
          Platform.isMacOS
              ? await Process.run('/usr/bin/ditto', [
                '-x',
                '-k',
                archive.path,
                staging.path,
              ])
              : Platform.isWindows
              ? await Process.run(_windowsTool('tar.exe'), [
                '-xf',
                archive.path,
                '-C',
                staging.path,
              ])
              : await Process.run('/usr/bin/unzip', [
                '-q',
                archive.path,
                '-d',
                staging.path,
              ]);
      if (extract.exitCode != 0) {
        throw StateError('Не удалось распаковать обновление');
      }

      var backendPath = '';
      if (backend != null) {
        final backendDir = await Directory('${work.path}/backend').create();
        final windows = Platform.isWindows;
        final unpack =
            windows
                ? await Process.run(_windowsTool('tar.exe'), [
                  '-xf',
                  backend.path,
                  '-C',
                  backendDir.path,
                ])
                : await Process.run('/usr/bin/unzip', [
                  '-q',
                  backend.path,
                  '-d',
                  backendDir.path,
                ]);
        final binary = File(
          '${backendDir.path}/LaLuneManager${windows ? '.exe' : ''}',
        );
        if (unpack.exitCode != 0 || !await binary.exists()) {
          throw const FormatException('Некорректный пакет сетевого модуля');
        }
        backendPath = binary.path;
      }

      final String payload;
      if (Platform.isMacOS) {
        final bundles =
            await staging
                .list()
                .where(
                  (entry) => entry is Directory && entry.path.endsWith('.app'),
                )
                .toList();
        if (bundles.length != 1 ||
            !await File(
              '${bundles.single.path}/Contents/Info.plist',
            ).exists()) {
          throw const FormatException('Некорректный пакет macOS');
        }
        payload = bundles.single.path;
        final binary = await Process.run('/usr/bin/defaults', [
          'read',
          '$payload/Contents/Info',
          'CFBundleExecutable',
        ]);
        final name = binary.stdout.toString().trim();
        if (binary.exitCode != 0 ||
            name.isEmpty ||
            name.contains('/') ||
            name == '.' ||
            name == '..') {
          throw const FormatException('Не найден исполняемый файл macOS');
        }
        final architecture = await Process.run('/usr/bin/file', [
          '-b',
          '$payload/Contents/MacOS/$name',
        ]);
        final expected = Abi.current() == Abi.macosArm64 ? 'arm64' : 'x86_64';
        if (architecture.exitCode != 0 ||
            !RegExp(
              '\\b$expected\\b',
            ).hasMatch(architecture.stdout.toString())) {
          throw const FormatException(
            'Обновление собрано для другой архитектуры',
          );
        }
        final verified = await Process.run('/usr/bin/codesign', [
          '--verify',
          '--deep',
          '--strict',
          payload,
        ]);
        if (verified.exitCode != 0) {
          throw const FormatException(
            'Подпись приложения macOS не прошла проверку',
          );
        }
      } else {
        final name = Platform.isWindows ? 'LaLune.exe' : 'LaLune';
        if (!await File('${staging.path}/$name').exists() ||
            !await Directory('${staging.path}/data').exists()) {
          throw const FormatException('Некорректный пакет LaLune');
        }
        payload = staging.path;
      }

      final windows = Platform.isWindows;
      final script = await _writeHelper(work, windows: windows);
      final args = [
        '$pid',
        target.path,
        payload,
        exe.path,
        work.path,
        Platform.isMacOS ? 'macos' : 'portable',
        backendPath,
        if (backend != null)
          '$home/.la-lune/LaLuneManager${windows ? '.exe' : ''}'
        else
          '',
      ];
      if (windows) {
        final manifest = await File('${work.path}/update.json').writeAsString(
          jsonEncode({
            'appPid': pid,
            'target': target.path,
            'payload': payload,
            'executable': exe.path,
            'backend': backendPath,
            'manager': args.last,
          }),
          flush: true,
        );
        await _startWindowsHelper(script, manifest, work);
      } else {
        await Process.start(
          '/bin/bash',
          [script.path, ...args],
          workingDirectory: work.parent.path,
          mode: ProcessStartMode.detached,
        );
      }
    } catch (_) {
      await staging.delete(recursive: true);
      rethrow;
    }
    await _stopBackend();
    exit(0);
  }

  static Future<void> _startWindowsHelper(
    File script,
    File manifest,
    Directory work,
  ) async {
    final helper = await Process.start(
      _windowsTool(r'WindowsPowerShell\v1.0\powershell.exe'),
      [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        script.path,
        '-Manifest',
        manifest.path,
      ],
      workingDirectory: work.parent.path,
      mode: ProcessStartMode.detached,
    );
    final ready = File('${work.path}/update-ready');
    final failure = File('${work.path}/update-error.log');
    final timeout = Stopwatch()..start();
    try {
      while (timeout.elapsed < const Duration(seconds: 12)) {
        if (await failure.exists()) {
          throw StateError((await failure.readAsString()).trim());
        }
        if (await ready.exists()) return;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      throw StateError(
        'Установщик Windows не подтвердил запуск. LaLune остаётся открытой.',
      );
    } catch (_) {
      helper.kill();
      rethrow;
    }
  }

  static Future<File> _writeHelper(
    Directory work, {
    required bool windows,
  }) async {
    final name = windows ? 'apply.ps1' : 'apply.sh';
    return File(
      '${work.path}/$name',
    ).writeAsString(await rootBundle.loadString('updater/$name'));
  }

  static String _windowsTool(String name) =>
      '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}\\System32\\$name';
}
