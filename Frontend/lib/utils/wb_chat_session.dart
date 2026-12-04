// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

const _fileName = 'session.wb-session';
const _maxSessionSize = 32 * 1024;
const _wbChatReadyMarker = 'LALUNE_WB_CHAT_READY';
Future<bool>? _desktopWbChatReady;

Future<bool> _startDesktopWbChat(String path) {
  final running = _desktopWbChatReady;
  if (running != null) return running;
  final ready = Completer<bool>();
  final result = ready.future;
  _desktopWbChatReady = result;

  void clear() {
    if (identical(_desktopWbChatReady, result)) _desktopWbChatReady = null;
  }

  unawaited(() async {
    try {
      final child = await Process.start(path, const <String>[]);
      final timeout = Timer(const Duration(minutes: 8), () {
        if (ready.isCompleted) return;
        ready.completeError(
          const FileSystemException('Playwright startup timed out'),
        );
        child.kill();
      });
      // Keep reading both pipes after the ready signal so installation or
      // driver output cannot block the helper process.
      unawaited(child.stderr.drain<void>());
      child.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(
            (line) {
              if (line == _wbChatReadyMarker && !ready.isCompleted) {
                timeout.cancel();
                ready.complete(true);
              }
            },
            onDone: () {
              timeout.cancel();
              if (!ready.isCompleted) {
                ready.completeError(
                  const FileSystemException('Playwright could not open Chromium'),
                );
              }
            },
          );
      await child.exitCode;
    } catch (error, stack) {
      if (!ready.isCompleted) ready.completeError(error, stack);
    } finally {
      clear();
    }
  }());
  return result;
}


Future<File> _sessionFile() async {
  final String directory;
  if (Platform.isAndroid) {
    directory = '${(await getApplicationSupportDirectory()).path}/la-lune';
  } else if (Platform.isIOS) {
    directory = (await getApplicationSupportDirectory()).path;
  } else {
    final home = Platform.environment[Platform.isWindows ? 'APPDATA' : 'HOME'];
    if (home == null || home.isEmpty) throw const FileSystemException();
    directory = '$home/.la-lune';
  }
  return File('$directory/$_fileName');
}

/// Validates the local ToTS file format without contacting the account.
String? _accountId(Uint8List bytes) {
  if (bytes.length > _maxSessionSize) return null;
  try {
    final data = jsonDecode(utf8.decode(bytes));
    if (data is! Map || data['version'] is! int || data['version'] != 1) {
      return null;
    }
    final id = data['user_id'];
    final token = data['access_token'];
    final key = data['validation_key'];
    final validId = RegExp(r'^[A-Za-z0-9_.:-]{1,256}$');
    final validSecret = RegExp(r'^[!-~]+$');
    if (id is! String ||
        !validId.hasMatch(id) ||
        id == '.' ||
        id == '..' ||
        token is! String ||
        !validSecret.hasMatch(token) ||
        (key != null && (key is! String || !validSecret.hasMatch(key)))) {
      return null;
    }
    return id;
  } on FormatException {
    return null;
  }
}

Future<Uint8List?> _readSession(File file) async {
  if (!await file.exists()) return null;
  final input = await file.open();
  try {
    final bytes = await input.read(_maxSessionSize + 1);
    return _accountId(bytes) == null ? null : bytes;
  } finally {
    await input.close();
  }
}

Future<String?> wbChatAccount() async {
  final bytes = await _readSession(await _sessionFile());
  return bytes == null ? null : _accountId(bytes);
}

Future<void> _writeSession(File destination, Uint8List bytes) async {
  final directory = await destination.parent.createTemp('.lalune-session-');
  try {
    final staging = await File('${directory.path}/$_fileName').create();
    if (Platform.isLinux || Platform.isMacOS) {
      final result = await Process.run('chmod', ['600', staging.path]);
      if (result.exitCode != 0) throw const FileSystemException();
    }
    await staging.writeAsBytes(bytes, flush: true);
    await staging.rename(destination.path);
  } finally {
    await directory.delete(recursive: true);
  }
}

Future<bool> openWbChatLogin() async {
  if (defaultTargetPlatform == TargetPlatform.android) {
    await const MethodChannel(
      'com.lalune/native',
    ).invokeMethod<void>('openWbChat');
    return true;
  }
  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    final bundle = File(Platform.resolvedExecutable).parent;
    final path = switch (Platform.operatingSystem) {
      'windows' => '${bundle.path}/lalune-wb-chat-login.exe',
      'macos' => '${bundle.parent.path}/Resources/lalune-wb-chat-login',
      _ => '${bundle.path}/lalune-wb-chat-login',
    };
    return _startDesktopWbChat(path);
  }
  if (!await launchUrl(
    Uri.https('chat.wb.ru'),
    mode: LaunchMode.externalApplication,
  )) {
    throw const FileSystemException();
  }
  return true;
}

Future<String?> _pickLinuxPath({required bool save}) async {
  final result = await Process.run('zenity', [
    '--file-selection',
    if (save) ...['--save', '--confirm-overwrite', '--filename=$_fileName'],
    '--title=${save ? 'Экспорт' : 'Импорт'} сессии ВБ Чата',
  ]);
  if (result.exitCode == 1) return null;
  if (result.exitCode != 0) throw const FileSystemException();
  return result.stdout.toString().replaceFirst(RegExp(r'\r?\n$'), '');
}

Future<bool> importWbChatSession() async {
  String? path;
  try {
    final picked = await FilePicker.platform.pickFiles(
      dialogTitle: 'Импорт сессии ВБ Чата',
      allowMultiple: false,
    );
    path = picked?.files.single.path;
  } catch (_) {
    if (!Platform.isLinux) rethrow;
    path = await _pickLinuxPath(save: false);
  }
  if (path == null) return false;
  final bytes = await _readSession(File(path));
  if (bytes == null) throw const FormatException();
  final destination = await _sessionFile();
  await destination.parent.create(recursive: true);
  await _writeSession(destination, bytes);
  return true;
}

Future<bool> exportWbChatSession({File? source}) async {
  final bytes = await _readSession(source ?? await _sessionFile());
  if (bytes == null) throw const FormatException();
  if (Platform.isIOS) {
    // The plugin stages iOS exports in Documents, which LaLune exposes in Files.
    return await const MethodChannel(
          'com.lalune/wb-chat-session',
        ).invokeMethod<bool>('export', bytes) ??
        false;
  }
  final writeLocally = Platform.isLinux || Platform.isMacOS;
  String? path;
  try {
    path = await FilePicker.platform.saveFile(
      dialogTitle: 'Экспорт сессии ВБ Чата',
      fileName: _fileName,
      bytes: writeLocally ? null : bytes,
      lockParentWindow: true,
    );
  } catch (_) {
    if (!Platform.isLinux) rethrow;
    path = await _pickLinuxPath(save: true);
  }
  if (path == null) return false;
  if (writeLocally) await _writeSession(File(path), bytes);
  return true;
}
