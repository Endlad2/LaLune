// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lalune/api/release_updates.dart';
import 'package:lalune/api/release_install.dart';
import 'package:lalune/models/update_info.dart';
import 'package:lalune/widgets/update_dialog.dart';

const _tag = '1.0.1-0abcdef';
const _date = '2026-12-08T10:00:00Z';

http.Response _payload({
  String tag = _tag,
  String date = _date,
  String? name = 'Версия 1.0.1',
  String? body = 'Исправлена кнопка подключения',
  List<Map<String, dynamic>> assets = const [],
}) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'tag_name': tag,
      'name': name,
      'body': body,
      'published_at': date,
      'html_url': 'https://unrelated.example/',
      'assets': assets,
    }),
  ),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  test('hides an update when the release does not list this platform', () async {
    Map<String, Object> release(String tag, String body) => {
      'tag_name': tag,
      'draft': false,
      'prerelease': false,
      'published_at': _date,
      'body': body,
      'assets': [],
    };
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/latest')) {
        return _payload(tag: '1.2.0', body: 'Платформы: iOS');
      }
      return http.Response.bytes(
        utf8.encode(
          jsonEncode([
            release('1.2.0', 'Платформы: iOS'),
            release('1.1.9', 'Платформы: Android'),
          ]),
        ),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final result = await ReleaseUpdates(
      client,
      installedTag: '1.0.0',
      platform: 'android',
    ).check();
    expect(result.update?.tag, '1.1.9');
  });

  test('shows an update when the platform is listed', () async {
    final client = MockClient(
      (_) async => _payload(body: 'Платформы: Android, iOS'),
    );
    final result = await ReleaseUpdates(
      client,
      installedTag: '1.0.0',
      platform: 'ios',
    ).check();
    expect(result.update?.tag, _tag);
  });

  test(
    'selects the highest installable preview despite later CI releases',
    () async {
      Map<String, Object> preview(String tag, String date, {bool apk = true}) =>
          {
            'tag_name': tag,
            'draft': false,
            'prerelease': true,
            'published_at': date,
            'assets': [
              if (apk)
                {
                  'name': 'LaLune-Android.apk',
                  'state': 'uploaded',
                  'size': 4096,
                  'digest': 'sha256:${'a' * 64}',
                },
            ],
          };

      final client = MockClient(
        (_) async => http.Response(
          jsonEncode([
            preview('1.1.9-0000000', '2026-12-12T13:00:00Z', apk: false),
            preview('1.1.7-23be91b', '2026-12-12T12:00:00Z'),
            preview('1.1.8-eca2c3b', '2026-12-12T11:00:00Z'),
          ]),
          200,
        ),
      );
      final result =
          await ReleaseUpdates(
            client,
            installedTag: '1.1.7-1b3ffd4',
            includePreviews: true,
            acceptAssets: (assets) => assets.containsKey('LaLune-Android.apk'),
          ).check();
      expect(result.latestTag, '1.1.8-eca2c3b');
      expect(result.update!.assets['LaLune-Android.apk'], isNotNull);
    },
  );

  test('skips releases without a complete desktop package', () async {
    Map<String, Object> asset(String name) => {
      'name': name,
      'state': 'uploaded',
      'size': 4096,
      'digest': 'sha256:${'a' * 64}',
    };
    Map<String, Object> release(
      String tag,
      List<Map<String, Object>> assets, {
      bool preview = false,
    }) => {
      'tag_name': tag,
      'draft': false,
      'prerelease': preview,
      'published_at': _date,
      'assets': assets,
    };
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/latest')) {
        return _payload(tag: '1.1.25', assets: [asset('LaLune-Android.apk')]);
      }
      expect(request.url.queryParameters['per_page'], '100');
      return http.Response(
        jsonEncode([
          release('1.1.24', [asset('LaLune-Linux-arm64.zip')]),
          release('1.1.23-1111111', [
            asset('LaLune-Linux-arm64.zip'),
            asset('Backend-Linux-arm64.zip'),
          ], preview: true),
          release('1.1.20', [
            asset('LaLune-Linux-arm64.zip'),
            asset('Backend-Linux-arm64.zip'),
          ]),
        ]),
        200,
      );
    });
    final result =
        await ReleaseUpdates(
          client,
          installedTag: '1.1.19',
          acceptAssets:
              (assets) =>
                  ReleaseInstall.matchingAsset(
                    assets,
                    'LaLune-Linux-arm64.zip',
                  ) !=
                  null,
        ).check();
    expect(result.update?.tag, '1.1.20');
  });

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

  test('uses verified metadata and constructs the exact asset URL', () async {
    final digest = 'a' * 64;
    final client = MockClient(
      (_) async => _payload(
        assets: [
          {
            'name': 'LaLune-Android.apk',
            'state': 'uploaded',
            'size': 4096,
            'digest': 'sha256:$digest',
            'browser_download_url': 'https://unrelated.example/download',
          },
          {
            'name': 'LaLune-Windows.zip',
            'state': 'uploaded',
            'size': 4096,
            'digest': null,
          },
          {
            'name': '../LaLune.apk',
            'state': 'uploaded',
            'size': 4096,
            'digest': 'sha256:$digest',
          },
        ],
      ),
    );
    final result = await ReleaseUpdates(client, installedTag: '1.0.0').check();
    final asset = result.update!.assets.values.single;
    expect(asset.sha256, digest);
    expect(asset.size, 4096);
    expect(
      asset.url.toString(),
      'https://github.com/Endlad2/LaLune/releases/download/$_tag/LaLune-Android.apk',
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
    expect(find.text('Доступно обновление LaLune'), findsOneWidget);
    expect(find.text(_tag), findsOneWidget);
    expect(find.text('Исправлена кнопка подключения'), findsOneWidget);
    await tester.tap(find.text('Открыть релиз'));
    await tester.pumpAndSettle();
    expect(opened, url);
    expect(tester.takeException(), isNull);
  });
}
