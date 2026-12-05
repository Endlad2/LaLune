// SPDX-License-Identifier: Apache-2.0
//
// Помощник MAX (lalune-max-turn) для MRTT на десктопе.
//
// MAX выдаёт TURN только своей странице, а ядро MRTT работает в packet-режиме
// без браузера. Помощник открывает Chromium с профилем пользователя, выбирает
// группу (`-pick`) и держит max-turn.json свежим, пока поднят туннель.

import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Ошибка помощника MAX с готовым текстом для пользователя.
class MaxTurnError implements Exception {
  const MaxTurnError(this.message);

  final String message;

  @override
  String toString() => message;
}

bool get _isDesktop =>
    Platform.isLinux || Platform.isWindows || Platform.isMacOS;

/// Каталог данных LaLune — тот же, где лежит max-binding.json.
Future<Directory> maxTurnDataDirectory() async {
  final String path;
  if (Platform.isAndroid || Platform.isIOS) {
    path = '${(await getApplicationSupportDirectory()).path}/la-lune';
  } else {
    final home = Platform.environment[Platform.isWindows ? 'APPDATA' : 'HOME'];
    if (home == null || home.isEmpty) throw const FileSystemException();
    path = '$home/.la-lune';
  }
  final directory = Directory(path);
  await directory.create(recursive: true);
  return directory;
}

/// Помощник лежит рядом с исполняемым файлом LaLune — так же, как
/// lalune-wb-chat-login. null, если его нет в сборке.
File? maxTurnHelper() {
  if (!_isDesktop) return null;
  final bundle = File(Platform.resolvedExecutable).parent;
  final path = switch (Platform.operatingSystem) {
    'windows' => '${bundle.path}/lalune-max-turn.exe',
    'macos' => '${bundle.parent.path}/Resources/lalune-max-turn',
    _ => '${bundle.path}/lalune-max-turn',
  };
  final file = File(path);
  return file.existsSync() ? file : null;
}

/// Открывает окно Chromium для выбора группы MAX.
///
/// Возвращает единственную строку JSON (`{"group_url":…,"group_id":…}`),
/// которую печатает помощник, либо null, если окно закрыли/истёк таймаут.
/// Ошибки приходят как [MaxTurnError].
Future<String?> pickMaxGroup() async {
  final helper = maxTurnHelper();
  if (helper == null) throw const MaxTurnError('Помощник MAX не найден.');
  final directory = await maxTurnDataDirectory();
  final profile = Directory('${directory.path}/max-browser');
  await profile.create(recursive: true);
  final ProcessResult result;
  try {
    result = await Process.run(helper.path, [
      '-pick',
      '-profile',
      profile.path,
    ]);
  } on ProcessException {
    throw const MaxTurnError('Не удалось запустить помощник MAX.');
  }
  final stderr = result.stderr.toString();
  if (result.exitCode == 0) {
    final lines = result.stdout
        .toString()
        .split(RegExp(r'\r?\n'))
        .where((line) => line.trim().isNotEmpty);
    return lines.isEmpty ? null : lines.last.trim();
  }
  if (result.exitCode == 3) return null;
  final lower = stderr.toLowerCase();
  if (lower.contains('chromium') || lower.contains('install')) {
    throw const MaxTurnError('Установите Chromium для MAX.');
  }
  throw const MaxTurnError('Не удалось открыть браузер для MAX.');
}

/// Держит max-turn.json свежим, пока работает туннель MRTT.
///
/// Помощник запускается фоновым процессом; [stop] завершает его при
/// отключении или ошибке подключения.
class MrttMaxTurn {
  MrttMaxTurn();

  static final MrttMaxTurn instance = MrttMaxTurn();

  Process? _process;

  bool get running => _process != null;

  /// false, если помощник не собран или привязка MAX ещё не выбрана.
  Future<bool> start() async {
    if (_process != null) return true;
    final helper = maxTurnHelper();
    if (helper == null) return false;
    final directory = await maxTurnDataDirectory();
    final binding = File('${directory.path}/max-binding.json');
    if (!await binding.exists()) return false;
    final profile = Directory('${directory.path}/max-browser');
    await profile.create(recursive: true);
    final output = File('${directory.path}/max-turn.json');
    final Process process;
    try {
      process = await Process.start(helper.path, [
        '-binding',
        binding.path,
        '-profile',
        profile.path,
        '-output',
        output.path,
        '-interval',
        '45',
      ]);
    } on ProcessException {
      return false;
    }
    _process = process;
    // Дренируем потоки: без чтения помощник может заблокироваться на записи.
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    unawaited(
      process.exitCode.whenComplete(() {
        if (identical(_process, process)) _process = null;
      }),
    );
    return true;
  }

  Future<void> stop() async {
    final process = _process;
    if (process == null) return;
    _process = null;
    try {
      process.kill();
    } catch (_) {
      // Процесс уже завершился.
    }
    try {
      await process.exitCode.timeout(const Duration(seconds: 5));
    } catch (_) {
      if (!Platform.isWindows) {
        try {
          process.kill(ProcessSignal.sigkill);
        } catch (_) {}
      }
    }
  }
}
