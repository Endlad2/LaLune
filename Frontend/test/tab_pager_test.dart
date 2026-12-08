// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/widgets/navbar.dart';
import 'package:lalune/widgets/tab_pager.dart';

void main() {
  testWidgets('swipe changes selected tab and preserves form on return', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: const Scaffold(
          body: TabPager(
            pages: [
              Center(child: TextField(key: ValueKey('config-name'))),
              Center(child: Text('settings body')),
              Center(child: Text('info body')),
              Center(child: Text('logs body')),
            ],
          ),
        ),
      ),
    );
    final input = find.byKey(const ValueKey('config-name'));
    await tester.enterText(input, 'saved draft');
    FocusManager.instance.primaryFocus?.unfocus();

    await tester.dragFrom(
      tester.getTopRight(find.byType(PageView)) + const Offset(-40, 100),
      const Offset(-620, 0),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<NavBar>(find.byType(NavBar)).currentIndex, 1);
    expect(find.text('settings body'), findsOneWidget);

    await tester.tap(find.text('Подключение'));
    await tester.pumpAndSettle();
    expect(tester.widget<NavBar>(find.byType(NavBar)).currentIndex, 0);
    expect(find.text('saved draft'), findsOneWidget);
  });

  testWidgets('distant Android shortcut does not build intermediate pages', (
    tester,
  ) async {
    final built = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: Scaffold(
          body: TabPager(
            pages: [
              for (var index = 0; index < 4; index++)
                Builder(
                  builder: (_) {
                    built.add(index);
                    return Center(child: Text('Body $index'));
                  },
                ),
            ],
          ),
        ),
      ),
    );
    expect(built, [0]);
    await tester.tap(find.text('Логи'));
    await tester.pumpAndSettle();
    expect(find.text('Body 3'), findsOneWidget);
    expect(tester.widget<NavBar>(find.byType(NavBar)).currentIndex, 3);
    expect(built, [0, 3]);
  });
}
