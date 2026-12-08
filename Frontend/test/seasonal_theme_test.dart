// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/theme/assets.dart';
import 'package:lalune/theme/seasonal_theme.dart';
import 'package:lalune/widgets/theme_picker_button.dart';
import 'package:lalune/widgets/moon_button.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('built-in packs have distinct connection artwork', () async {
    final cache = await Directory.systemTemp.createTemp('lalune-theme-test-');
    addTearDown(() => cache.delete(recursive: true));
    final connectionArt = <String>{};
    List<int>? classicWallpaper;
    for (final season in LaLuneSeason.values) {
      final pack = await ThemePack.load(season, cacheRoot: cache);
      expect(pack.directory.path, endsWith(season.archiveName));
      final nextMoon =
          await File('${pack.directory.path}/${Assets.lune}').readAsBytes();
      final wallpaper =
          await File('${pack.directory.path}/${Assets.background}').length();
      expect(wallpaper, greaterThan(1024));
      final prefix =
          await File(
            '${pack.directory.path}/${Assets.background}',
          ).openRead(0, 100000).expand((bytes) => bytes).toList();
      expect(connectionArt.add(nextMoon.join(',')), isTrue);
      if (classicWallpaper == null) {
        classicWallpaper = prefix;
      } else {
        expect(prefix, isNot(orderedEquals(classicWallpaper!)));
      }
    }
  });

  testWidgets('connection button switches artwork without remounting', (
    tester,
  ) async {
    final cache = await tester.runAsync(
      () => Directory.systemTemp.createTemp(),
    );
    addTearDown(() => cache!.delete(recursive: true));
    Future<bool> select(LaLuneSeason _) async => true;
    const shell = MaterialApp(
      home: Scaffold(body: MoonButton(connected: false, onTap: _noop)),
    );
    for (final season in LaLuneSeason.values) {
      final pack = await tester.runAsync(
        () => ThemePack.load(season, cacheRoot: cache),
      );
      await tester.pumpWidget(
        SeasonalTheme(
          season: season,
          pack: pack,
          changing: false,
          onSelect: select,
          child: shell,
        ),
      );
      final img = tester.widget<Image>(
        find.descendant(
          of: find.byType(MoonButton),
          matching: find.byType(Image),
        ),
      );
      expect(
        ((img.image as ResizeImage).imageProvider as FileImage).file.path,
        endsWith('/${season.archiveName}/${Assets.lune}'),
      );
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

void _noop() {}
