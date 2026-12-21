// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/server_ssh_install.dart';
import 'saved_servers.dart';

class ServerInstallState {
  const ServerInstallState({
    this.running = false,
    this.percent = 0,
    this.status = '',
    this.result,
    this.error,
    this.logs = const [],
  });

  final bool running;
  final int percent;
  final String status;
  final ServerInstallResult? result;
  final String? error;
  final List<String> logs;
}

final serverInstallJobProvider =
    StateNotifierProvider<ServerInstallJob, ServerInstallState>(
      (ref) => ServerInstallJob(ref),
    );

class ServerInstallJob extends StateNotifier<ServerInstallState> {
  ServerInstallJob(this._ref) : super(const ServerInstallState());

  final Ref _ref;

  static const _native = MethodChannel('com.lalune/native');
  bool get _android =>
      defaultTargetPlatform == TargetPlatform.android && !kIsWeb;

  Future<ServerInstallResult?> run(
    Future<ServerInstallResult> Function(void Function(String, int?)) install, {
    ({SshServerProtocol protocol, String host, int port, String sshUser})?
    server,
    Map<String, String>? Function()? sshAccess,
  }) async {
    if (state.running) return null;
    state = const ServerInstallState(running: true, status: 'Подготовка');
    var foregroundStarted = false;
    try {
      if (_android) {
        await _native.invokeMethod<void>('startServerInstallForeground');
        foregroundStarted = true;
      }
      final result = await install(_report);
      String? saveError;
      if (server != null && supportsSavedServers) {
        try {
          await saveInstalledServer(
            _ref,
            protocol: server.protocol,
            host: server.host,
            port: server.port,
            sshUser: server.sshUser,
            result: result,
            sshAccess: sshAccess?.call(),
          );
          _report('Сервер сохранён в настройках', null);
        } catch (_) {
          saveError =
              'Сервер работает, но сохранить его на телефоне не удалось.';
          _report(saveError, null);
        }
      }
      final message = result.updated ? 'Сервер обновлён' : 'Сервер установлен';
      _report(message, 100);
      state = ServerInstallState(
        percent: 100,
        status: message,
        result: result,
        error: saveError,
        logs: state.logs,
      );
      return result;
    } catch (error) {
      final message = switch (error) {
        FormatException() => 'Проверь формат SSH-ключа и его пароль.',
        SSHKeyDecodeError() => 'Не удалось прочитать SSH-ключ или его пароль.',
        SSHHostkeyError() =>
          'Ключ сервера SSH не совпал или подтверждение отменено.',
        SSHAuthError() =>
          'Сервер отклонил вход по SSH. Проверь логин и данные входа.',
        SocketException() || SSHSocketError() =>
          'Не удалось подключиться к SSH. Проверь IP, порт и доступность сервера.',
        TimeoutException() => 'Сервер не ответил за отведённое время.',
        StateError(:final message) => message,
        PlatformException(:final message) =>
          message ?? 'Не удалось запустить установку.',
        _ => 'SSH-подключение или установка прервались.',
      };
      _report('Ошибка установки: $message', null);
      state = ServerInstallState(
        percent: state.percent,
        status: 'Ошибка установки',
        error: message,
        logs: state.logs,
      );
      return null;
    } finally {
      if (foregroundStarted) {
        await _notification('finishServerInstallForeground');
      }
    }
  }

  void _report(String message, int? percent) {
    final previous = state;
    final next =
        percent == null || percent < previous.percent
            ? previous.percent
            : percent;
    final logs = [...previous.logs, '[Установка сервера] $message'];
    if (logs.length > 500) logs.removeAt(0);
    state = ServerInstallState(
      running: true,
      percent: next,
      status: percent == null ? previous.status : message,
      logs: logs,
    );
    if (_android && percent != null && next != previous.percent) {
      unawaited(_notification('updateServerInstallForeground'));
    }
  }

  Future<void> _notification(String method) async {
    try {
      await _native.invokeMethod<void>(method, {
        'percent': state.percent,
        'status': state.status,
      });
    } on PlatformException {
      // An unavailable notification does not affect the SSH job.
    } on MissingPluginException {
      // The Flutter preview can run on a host without the Android service.
    }
  }

  void clearLogs() {
    state = ServerInstallState(
      running: state.running,
      percent: state.percent,
      status: state.status,
      error: state.error,
      result: state.result,
    );
  }
}
