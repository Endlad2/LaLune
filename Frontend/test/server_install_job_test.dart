import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/api/server_ssh_install.dart';
import 'package:lalune/state/saved_servers.dart';
import 'package:lalune/state/server_install_job.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('stores panel access and preserves it across an update', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('com.lalune/native');
    var stored = '[]';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'readSavedServers') return stored;
      if (call.method == 'writeSavedServers')
        stored = call.arguments['servers'] as String;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final job = container.read(serverInstallJobProvider.notifier);
    const server = (
      protocol: SshServerProtocol.rovs,
      host: '192.0.2.10',
      port: 2222,
      sshUser: 'root',
    );
    await job.run(
      (_) async => (
        panel: 'https://192.0.2.10:46102',
        panelUser: 'operator',
        password: 'fixture',
        tunnelPassword: 'access-fixture',
        updated: false,
      ),
      server: server,
      sshAccess: () => {'fingerprint': 'SHA256:test-only', 'password': 'ssh-fixture'},
    );
    await job.run(
      (_) async => (
        panel: 'https://192.0.2.10:46102',
        panelUser: null,
        password: null,
        tunnelPassword: null,
        updated: true,
      ),
      server: server,
    );
    final saved = (await container.read(savedServersProvider.future)).single;
    expect(saved['panelUser'], 'operator');
    expect(saved['password'], 'fixture');
    expect(saved['port'], 2222);
    expect(saved['sshAccess']['fingerprint'], 'SHA256:test-only');
    expect(saved['sshAccess']['password'], 'ssh-fixture');
  });

  test('keeps progress and history outside the installation dialog', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('com.lalune/native');
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final job = container.read(serverInstallJobProvider.notifier);
    final received = Completer<void>();
    final finish = Completer<ServerInstallResult>();
    final running = job.run((report) {
      report('Проверка портов', 16);
      report('Строка SSH', null);
      report('Подготовка сервера', 10);
      received.complete();
      return finish.future;
    });
    await received.future;
    final active = container.read(serverInstallJobProvider);
    expect(active.running, isTrue);
    expect(active.percent, 16);
    expect(active.logs, contains('[Установка сервера] Строка SSH'));
    expect(
      await job.run((_) async => throw StateError('parallel install')),
      isNull,
    );
    finish.complete((
      panel: null,
      password: null,
      tunnelPassword: null,
      panelUser: null,
      updated: true,
    ));
    await running;
    final done = container.read(serverInstallJobProvider);
    expect(done.percent, 100);
    expect(done.running, isFalse);
    expect(done.status, 'Сервер обновлён');
    expect(calls.first.method, 'startServerInstallForeground');
    expect(calls.last.method, 'finishServerInstallForeground');
    expect(calls.last.arguments['percent'], 100);
  });
}
