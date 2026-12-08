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
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('ToTS saves a VK Workspace guest call link', (tester) async {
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
          Settings().toJson(),
        ),
        '/configs' => '[{"id":7,"protocol":"ToTS"}]',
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
    final label = find.text('VK Workspace · ссылка на звонок');
    await tester.scrollUntilVisible(label, 240, scrollable: scroll);
    final field = find.descendant(
      of: find.ancestor(of: label, matching: find.byType(Row)).first,
      matching: find.byType(TextField),
    );
    const link = 'https://calls.myteam.mail.ru/join/test-invite';
    await tester.enterText(field, link);
    final save = find.text('Сохранить настройки');
    await tester.scrollUntilVisible(save, 280, scrollable: scroll);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(saved?['totsVkWorkspaceCallLink'], link);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final protocol in ['ToTS', 'MRTT']) {
    testWidgets('$protocol controls fit a narrow screen', (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(320, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final client = MockClient((request) async => http.Response(
            switch (request.url.path) {
              '/settings' => jsonEncode(Settings().toJson()),
              '/configs' => '[{"id":7,"protocol":"$protocol"}]',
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
      final label = find.text(protocol == 'ToTS' ? 'Провайдеры' : 'Транспорт и DNS');
      await tester.scrollUntilVisible(label, 240, scrollable: list);
      expect(find.text('Workers'), findsOneWidget);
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
