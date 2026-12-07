// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/theme/assets.dart';
import 'package:lalune/theme/seasonal_theme.dart';
import 'package:lalune/widgets/theme_picker_button.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('built-in packs extract and share the classic moon', () async {
    final cache = await Directory.systemTemp.createTemp('lalune-theme-test-');
    addTearDown(() => cache.delete(recursive: true));
    List<int>? moon;
    List<int>? classicWallpaper;
    for (final season in LaLuneSeason.values) {
      final pack = await ThemePack.load(season, cacheRoot: cache);
      expect(pack.directory.path, endsWith(season.archiveName));
      final nextMoon = await File('${pack.directory.path}/${Assets.lune}')
          .readAsBytes();
      final wallpaper = await File(
        '${pack.directory.path}/${Assets.background}',
      ).length();
      expect(wallpaper, greaterThan(1024));
      final prefix = await File('${pack.directory.path}/${Assets.background}')
          .openRead(0, 100000)
          .expand((bytes) => bytes)
          .toList();
      if (moon == null) {
        moon = nextMoon;
        classicWallpaper = prefix;
      } else {
        expect(nextMoon, orderedEquals(moon));
        expect(prefix, isNot(orderedEquals(classicWallpaper!)));
      }
    }
  });

  testWidgets('theme picker selects Christmas using the toolbar', (
    tester,
  ) async {
    var selected = LaLuneSeason.classic;
    await tester.pumpWidget(
      SeasonalTheme(
        pack: null,
        changing: false,
        season: selected,
        onSelect: (season) async {
          selected = season;
          return true;
        },
        child: const MaterialApp(
          home: Scaffold(body: Center(child: ThemePickerButton())),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Тема: Классическая'));
    await tester.pumpAndSettle();
    expect(find.text('Хэллоуин'), findsOneWidget);
    await tester.tap(find.text('Новогодняя'));
    await tester.pumpAndSettle();
    expect(selected, LaLuneSeason.christmas);
    expect(tester.takeException(), isNull);
  });
}
