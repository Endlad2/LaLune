// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lalune/api/release_updates.dart';
import 'package:lalune/models/update_info.dart';
import 'package:lalune/widgets/update_dialog.dart';

const _tag = '1.0.1-0abcdef';
const _date = '2026-12-08T10:00:00Z';

http.Response _payload({
  String tag = _tag,
  String date = _date,
  String? name = 'Версия 1.0.1',
  String? body = 'Исправлена кнопка подключения',
}) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'tag_name': tag,
      'name': name,
      'body': body,
      'published_at': date,
      'html_url': 'https://unrelated.example/',
    }),
  ),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  test(
    'loads the latest release name, UTF-8 changelog and exact project link',
    () async {
      final client = MockClient((req) async {
        expect(
          req.url.toString(),
          'https://api.github.com/repos/Endlad2/LaLune/releases/latest',
        );
        return _payload();
      });
      final result =
          await ReleaseUpdates(client, installedTag: '1.0.0').check();
      final update = result.update!;
      expect(update.name, 'Версия 1.0.1');
      expect(update.changelog, 'Исправлена кнопка подключения');
      expect(
        update.url.toString(),
        'https://github.com/Endlad2/LaLune/releases/tag/$_tag',
      );
    },
  );

  test(
    'does not offer an already installed release or a lower version',
    () async {
      final client = MockClient((_) async => _payload());
      for (final tag in ['v$_tag', '1.0.2', 'dev']) {
        final result = await ReleaseUpdates(client, installedTag: tag).check();
        expect(result.latestTag, _tag);
        expect(result.update, isNull);
      }
    },
  );

  test('orders same-version CI releases by date, not git suffix', () async {
    const current = '1.0.1-fffffff';
    for (final (date, newer) in [
      ('2026-12-07T10:00:00Z', true),
      ('2026-12-08T11:00:00Z', false),
    ]) {
      final client = MockClient(
        (request) async =>
            request.url.path.endsWith('/latest')
                ? _payload()
                : _payload(tag: current, date: date),
      );
      final result =
          await ReleaseUpdates(client, installedTag: current).check();
      expect(result.update != null, newer);
    }
  });

  test('distinguishes GitHub rate limiting from no updates', () async {
    final client = MockClient((_) async => http.Response('{}', 403));
    await expectLater(
      ReleaseUpdates(client, installedTag: '1.0.0').check(),
      throwsStateError,
    );
  });

  testWidgets('update modal shows changelog and opens the exact release', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 570));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final url = Uri.https('github.com', '/Endlad2/LaLune/releases/tag/$_tag');
    Uri? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder:
                (context) => TextButton(
                  onPressed:
                      () => showReleaseUpdate(
                        context,
                        UpdateInfo(
                          tag: _tag,
                          name: 'Версия 1.0.1',
                          url: url,
                          changelog: 'Исправлена кнопка подключения',
                          publishedAt: DateTime.parse(_date),
                        ),
                        openRelease: (uri) async {
                          opened = uri;
                          return true;
                        },
                      ),
                  child: const Text('Проверить'),
                ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Проверить'));
    await tester.pumpAndSettle();
    expect(find.text('Доступно обновление: Версия 1.0.1'), findsOneWidget);
    expect(find.text('Исправлена кнопка подключения'), findsOneWidget);
    await tester.tap(find.text('Открыть релиз'));
    await tester.pumpAndSettle();
    expect(opened, url);
    expect(tester.takeException(), isNull);
  });
}
