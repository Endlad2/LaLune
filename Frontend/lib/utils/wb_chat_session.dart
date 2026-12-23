// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart' show MethodChannel, rootBundle;
import 'package:path_provider/path_provider.dart';

const _fileName = 'session.wb-session';
const _maxSessionSize = 32 * 1024;

Future<File> _sessionFile() async {
  final String directory;
  if (Platform.isAndroid) {
    directory = '${(await getApplicationSupportDirectory()).path}/la-lune';
  } else if (Platform.isIOS) {
    String? shared;
    try {
      shared = await const MethodChannel('com.lalune/bindings')
          .invokeMethod<String>('directory');
    } catch (_) {
      shared = null;
    }
    directory = (shared != null && shared.isNotEmpty)
        ? shared
        : (await getApplicationSupportDirectory()).path;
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
    final invalidId = RegExp(r'[^A-Za-z0-9_.:-]');
    final invalidSecret = RegExp(r'[^!-~]');
    bool validSecret(Object? value) =>
        value is String && value.isNotEmpty && !invalidSecret.hasMatch(value);
    if (id is! String ||
        id.isEmpty ||
        id.length > 256 ||
        invalidId.hasMatch(id) ||
        id == '.' ||
        id == '..' ||
        !validSecret(token) ||
        (key != null && !validSecret(key))) {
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

/// Событие «сессия ВБ Чата сохранена сама».
///
/// Android-страница ВБ Чата каждые 3 секунды проверяет адрес и, когда открыта
/// https://chat.wb.ru/profile/privacySettings, сохраняет сессию и сообщает об
/// этом сюда: UI обновляет состояние, а ядро ToTS берёт новый файл при
/// следующем подключении.
final wbChatSessionSaved = StreamController<String>.broadcast();

/// Сообщает приложению, что сессия сохранена и её можно использовать.
void _announce(String account) {
  if (!wbChatSessionSaved.isClosed) wbChatSessionSaved.add(account);
}

bool _wbChatEventsBound = false;

void _bindWbChatEvents() {
  if (_wbChatEventsBound) return;
  _wbChatEventsBound = true;
  const MethodChannel('com.lalune/native').setMethodCallHandler((call) async {
    if (call.method == 'wbSessionSaved' && call.arguments is String) {
      wbChatSessionSaved.add(call.arguments as String);
    }
    return null;
  });
}

/// Запускает постоянную страницу ВБ Чата (Android): вход и проверка адреса
/// происходят без участия пользователя.
Future<void> watchWbChatSession() async {
  if (defaultTargetPlatform != TargetPlatform.android) return;
  final script = await rootBundle.loadString('auth/wb_chat_session.js');
  await const MethodChannel('com.lalune/native')
      .invokeMethod<bool>('startWbChatSession', script);
}

/// Останавливает постоянную страницу ВБ Чата.
Future<void> stopWbChatSession() async {
  if (defaultTargetPlatform != TargetPlatform.android) return;
  await const MethodChannel('com.lalune/native')
      .invokeMethod<bool>('stopWbChatSession');
}

Future<bool> openWbChatLogin({File? destination}) async {
  final platform = defaultTargetPlatform;
  final file = destination ?? await _sessionFile();
  if (platform == TargetPlatform.android || platform == TargetPlatform.iOS) {
    if (platform == TargetPlatform.android) _bindWbChatEvents();
    final script = await rootBundle.loadString('auth/wb_chat_session.js');
    final android = platform == TargetPlatform.android;
    final result = await MethodChannel(
      android ? 'com.lalune/native' : 'com.lalune/wb-chat-session',
    ).invokeMethod<String>(android ? 'openWbChat' : 'login', script);
    if (result == null) return false;
    final bytes = Uint8List.fromList(utf8.encode(result));
    final account = _accountId(bytes);
    if (account == null) throw const FormatException();
    await file.parent.create(recursive: true);
    await _writeSession(file, bytes);
    _announce(account);
    return true;
  }
  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    final bundle = File(Platform.resolvedExecutable).parent;
    final path = switch (Platform.operatingSystem) {
      'windows' => '${bundle.path}/lalune-wb-chat-login.exe',
      'macos' => '${bundle.parent.path}/Resources/lalune-wb-chat-login',
      _ => '${bundle.path}/lalune-wb-chat-login',
    };
    await file.parent.create(recursive: true);
    final directory = await file.parent.createTemp('.lalune-login-');
    try {
      final staging = File('${directory.path}/$_fileName');
      final result = await Process.run(path, ['--session-path', staging.path]);
      if (result.exitCode == 3) return false;
      if (result.exitCode != 0) throw const FileSystemException();
      final bytes = await _readSession(staging);
      if (bytes == null) throw const FormatException();
      final account = _accountId(bytes);
      await _writeSession(file, bytes);
      if (account != null) _announce(account);
      return true;
    } finally {
      await directory.delete(recursive: true);
    }
  }
  throw UnsupportedError('WB Chat login');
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
  final account = _accountId(bytes);
  if (account != null) _announce(account);
  return true;
}

Future<bool> exportWbChatSession({File? source}) async {
  final bytes = await _readSession(source ?? await _sessionFile());
  if (bytes == null) throw const FormatException();
  if (Platform.isIOS) {
    // The plugin stages iOS exports in Documents, which LaLune exposes in Files.
    return await const MethodChannel('com.lalune/wb-chat-session')
            .invokeMethod<bool>('export', bytes) ??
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
