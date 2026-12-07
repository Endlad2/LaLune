// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/widgets/point_dialog.dart';

Widget _host({required bool reduceMotion}) => MaterialApp(
  home: MediaQuery(
    data: MediaQueryData(disableAnimations: reduceMotion),
    child: Scaffold(
      body: Center(
        child: Builder(
          builder: (context) => FilledButton(
            onPressed: () async {
              final choice = await showPointDialog<String>(
                context: context,
                barrierDismissible: false,
                builder: (context) => AlertDialog(
                  title: const Text('Выбор'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context, 'done'),
                      child: const Text('Готово'),
                    ),
                  ],
                ),
              );
              if (context.mounted && choice == 'done') {
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('Сохранено')));
              }
            },
            child: const Text('Открыть'),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('grows from the center and returns the selected result', (
    tester,
  ) async {
    await tester.pumpWidget(_host(reduceMotion: false));
    await tester.tap(find.text('Открыть'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 45));
    final transition = find.ancestor(
      of: find.byType(AlertDialog),
      matching: find.byType(ScaleTransition),
    );
    final during = tester.widget<ScaleTransition>(transition);
    expect(during.alignment, Alignment.center);
    expect(during.scale.value, allOf(greaterThan(0), lessThan(1)));

    await tester.pumpAndSettle();
    expect(tester.widget<ScaleTransition>(transition).scale.value, 1);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(find.text('Выбор'), findsOneWidget);
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    expect(find.text('Сохранено'), findsOneWidget);
  });

  testWidgets('skips the animation when reduced motion is enabled', (
    tester,
  ) async {
    await tester.pumpWidget(_host(reduceMotion: true));
    await tester.tap(find.text('Открыть'));
    await tester.pump();
    expect(find.text('Выбор'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.byType(AlertDialog),
        matching: find.byType(ScaleTransition),
      ),
      findsNothing,
    );
  });
}
