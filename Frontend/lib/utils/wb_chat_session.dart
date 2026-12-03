// SPDX-License-Identifier: Apache-2.0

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
      'windows' => '${bundle.path}/lalune-web-login.exe',
      'macos' => '${bundle.parent.path}/Resources/lalune-web-login',
      _ => '${bundle.path}/lalune-web-login',
    };
    final result = await Process.run(path, ['--wb-chat', '--timeout', '15m']);
    if (result.exitCode != 0) throw const FileSystemException();
    return true;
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
