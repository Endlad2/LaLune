import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lalune/api/api_client.dart';
import 'package:lalune/models/settings.dart';
import 'package:lalune/pages/settings_page.dart';
import 'package:lalune/state/configs_notifier.dart';
import 'package:lalune/state/providers.dart';
import 'package:lalune/state/saved_servers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('server installation opens before selecting a profile', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = MockClient((request) async => http.Response(
      switch (request.url.path) {
        '/settings' => jsonEncode(Settings().toJson()),
        '/configs' => '[]',
        '/vk/token/state' => '{"hasToken":false}',
        _ => '{}',
      },
      200,
    ));
    addTearDown(client.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(ApiClient(httpClient: client)),
        savedServersProvider.overrideWith((_) async => [
          {
            'key': 'tots:192.0.2.10:22',
            'protocol': 'ToTS',
            'host': '192.0.2.10',
            'port': 22,
            'sshUser': 'root',
            'sshAccess': {'fingerprint': 'SHA256:fixture', 'password': 'test-only'},
          },
        ]),
      ],
      child: const MaterialApp(home: Scaffold(body: SettingsPage())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Основные настройки'), findsNothing);
    await tester.tap(find.text('Панель'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Установить на сервер'));
    await tester.pumpAndSettle();
    expect(find.text('Установка сервера'), findsOneWidget);
    expect(find.text('Скопировать команду'), findsOneWidget);
    await tester.tap(find.text('CSQTT 2.5 / 2.1.9'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('RoVS').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Установить по SSH'));
    await tester.pumpAndSettle();
    expect(find.text('Выбрать VPS'), findsOneWidget);
    await tester.tap(find.text('root@192.0.2.10:22'));
    await tester.pumpAndSettle();
    expect(find.text('Установка RoVS'), findsOneWidget);
    expect(find.text('Установить'), findsOneWidget);
    expect(find.text('Пароль SSH'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('iOS Soar saves its domain and IPv4 rules in the same list', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Map<String, dynamic>? saved;
    final client = MockClient((request) async {
      if (request.url.path == '/settings' && request.method != 'GET') {
        saved = jsonDecode(request.body) as Map<String, dynamic>;
      }
      return http.Response(switch (request.url.path) {
        '/settings' when request.method == 'GET' => jsonEncode(
          Settings(
            ipRoutingMode: 'whitelist',
            ipRoutingIps: '203.0.113.0/24',
            iosRoutingDomains: 'initial.example',
          ).toJson(),
        ),
        '/configs' => '[{"id":11,"protocol":"Soar","name":"iOS Soar"}]',
        '/configs/selected' => '{"id":11}',
        '/vk/token/state' => '{"hasToken":false}',
        _ => '{"ok":true}',
      }, 200);
    });
    addTearDown(client.close);
    await tester.pumpWidget(ProviderScope(
      overrides: [apiClientProvider.overrideWithValue(ApiClient(httpClient: client))],
      child: const MaterialApp(home: Scaffold(body: SettingsPage())),
    ));
    await tester.pumpAndSettle();
    final list = find.byType(Scrollable).first;
    final domain = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.labelText == 'Домены',
    );
    await tester.scrollUntilVisible(domain, 220, scrollable: list);
    expect(find.text('initial.example'), findsOneWidget);
    await tester.enterText(domain, 'only.example');
    final save = find.text('Сохранить настройки');
    await tester.scrollUntilVisible(save, 280, scrollable: list);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(saved?['iosRoutingDomains'], 'only.example');
    expect(saved?['ipRoutingIps'], '203.0.113.0/24');
    expect(saved?['ipRoutingMode'], 'whitelist');
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant({TargetPlatform.iOS}));

  testWidgets('ToTS reads the Workspace profile and saves its worker share', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final config = base64Url.encode(utf8.encode(jsonEncode({
      'provider': 'workspace',
      // A server can select Workspace without sending any fields for it.
      'provider_data': {'max': <String, dynamic>{}},
      'mtu': 1320,
    })));
    Map<String, dynamic>? saved;
    final client = MockClient((request) async {
      if (request.url.path == '/settings' && request.method != 'GET') {
        saved = jsonDecode(request.body) as Map<String, dynamic>;
      }
      return http.Response(switch (request.url.path) {
        '/settings' when request.method == 'GET' => jsonEncode(
          Settings().toJson(),
        ),
        '/configs' => jsonEncode([{'id': 7, 'protocol': 'ToTS', 'rawLink': 'tots://$config'}]),
        '/configs/selected' => '{"id":7}',
        '/vk/token/state' => '{"hasToken":false}',
        _ => '{"ok":true}',
      }, 200);
    });
    addTearDown(client.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(httpClient: client)),
        ],
        child: const MaterialApp(home: Scaffold(body: SettingsPage())),
      ),
    );
    await tester.pumpAndSettle();

    final scroll = find.byType(Scrollable).first;
    expect(find.text('1320'), findsOneWidget);
    final label = find.text('VK Workspace');
    await tester.scrollUntilVisible(label, 240, scrollable: scroll);
    expect(find.text('VK Workspace · ссылка на звонок'), findsNothing);
    Finder inWorkspace(Finder matcher) => find.descendant(
      of: find.byWidget(
        tester.element(label).findAncestorWidgetOfExactType<Column>()!,
      ),
      matching: matcher,
    );
    Finder toggle() => inWorkspace(find.byType(Switch));
    expect(tester.widget<Switch>(toggle()).value, isTrue);
    tester.widget<Switch>(toggle()).onChanged!(false);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle()).value, isFalse);
    tester.widget<Switch>(toggle()).onChanged!(true);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(toggle()).value, isTrue);
    final field = inWorkspace(find.byType(TextField));
    expect(tester.widget<TextField>(field).readOnly, isFalse);
    await tester.ensureVisible(field);
    await tester.enterText(field, '50');
    final save = find.text('Сохранить настройки');
    await tester.scrollUntilVisible(save, 280, scrollable: scroll);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(saved?['totsVkWorkspaceEnabled'], isTrue);
    expect(saved?['totsVkWorkspacePercent'], 50);
    expect(saved?.containsKey('totsVkWorkspaceCallLink'), isFalse);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final protocol in ['ToTS', 'MRTT', 'Jorey']) {
    testWidgets('$protocol controls fit a narrow screen', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(320, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final client = MockClient((request) async => http.Response(
            switch (request.url.path) {
              '/settings' => jsonEncode(Settings().toJson()),
              '/configs' => '[{"id":7,"protocol":"$protocol","peer":"192.0.2.1:4141"}]',
              '/configs/selected' => '{"id":7}',
              '/vk/token/state' => '{"hasToken":false}',
              _ => '{}',
            },
            200,
          ));
      addTearDown(client.close);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(httpClient: client)),
        ],
        child: const MaterialApp(home: Scaffold(body: SettingsPage())),
      ));
      await tester.pumpAndSettle();
      final list = find.byType(Scrollable).first;
      if (protocol == 'Jorey') {
        expect(find.text('Сервер WSS: 192.0.2.1:4141'), findsOneWidget);
        expect(find.text('Workers'), findsNothing);
        expect(find.text('Авторизация'), findsNothing);
        expect(find.text('Продвинутые настройки'), findsNothing);
      } else {
        final label =
            find.text(protocol == 'ToTS' ? 'Провайдеры' : 'Транспорт и DNS');
        await tester.scrollUntilVisible(label, 240, scrollable: list);
        expect(find.text('Workers'), findsOneWidget);
      }
      await tester.scrollUntilVisible(
        find.text('Сохранить настройки'),
        240,
        scrollable: list,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.linux]) {
    testWidgets('manual VK sign-in and advanced options on $platform',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final client = MockClient((request) async {
        return http.Response(
          switch (request.url.path) {
            '/settings' => jsonEncode(Settings().toJson()),
            '/configs' => '[{"id":7,"protocol":"CSQTT"}]',
            '/configs/selected' when request.method == 'GET' => '{"id":7}',
            '/vk/token/state' => '{"hasToken":false}',
            _ => '{}',
          },
          200,
        );
      });
      addTearDown(client.close);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(ApiClient(httpClient: client)),
        ],
        child: const MaterialApp(home: Scaffold(body: SettingsPage())),
      ));
      await tester.pumpAndSettle();

      final hashes = find.text('Хеши (через запятую или +)');
      final login = find.widgetWithText(OutlinedButton, 'Войти');
      expect(hashes, findsOneWidget);
      expect(login, findsOneWidget);
      expect(tester.getTopLeft(login).dy,
          greaterThan(tester.getBottomLeft(hashes).dy));

      // The page is a single ListView; a nested TextField must not make the
      // scroll target ambiguous.
      final list = find.byType(Scrollable).first;
      final sleep = find.text('Auto-sleep tunnel');
      if (platform == TargetPlatform.android) {
        await tester.scrollUntilVisible(sleep, 280, scrollable: list);
        expect(sleep, findsOneWidget);
      } else {
        await tester.scrollUntilVisible(find.text('Сохранить настройки'), 280,
            scrollable: list);
        expect(sleep, findsNothing);
      }
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SettingsPage)),
        listen: false,
      );
      await container.read(configsProvider.notifier).select(null);
      await tester.pumpAndSettle();

      expect(find.text('Аккаунт ВКонтакте'), findsOneWidget);
      expect(find.text('Аккаунт ВБ Чата'), findsOneWidget);
      expect(find.text('Войти в аккаунт ВБ'), findsOneWidget);
      expect(login, findsOneWidget);
      expect(hashes, findsNothing);
      expect(find.text('Основные настройки'), findsNothing);
      expect(find.text('Сохранить настройки'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant({platform}));
  }
}
