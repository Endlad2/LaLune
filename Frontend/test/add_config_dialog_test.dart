import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/pages/add_config_dialog.dart';

void main() {
  testWidgets('keeps the link field visible above a landscape keyboard', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 720);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            return TextButton(
              onPressed: () => showAddConfigDialog(context),
              child: const Text('open'),
            );
          },
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(TextField));
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 350);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.byType(TextField));
    final viewport = tester.getRect(find.byType(SingleChildScrollView).last);
    expect(rect.bottom, lessThanOrEqualTo(370));
    expect(rect.top, greaterThanOrEqualTo(viewport.top));
    expect(rect.bottom, lessThanOrEqualTo(viewport.bottom));
  });

  testWidgets('does not cover the page with a modal scrim', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            return TextButton(
              onPressed: () => showAddConfigDialog(context),
              child: const Text('open-no-scrim'),
            );
          },
        ),
      ),
    );

    await tester.tap(find.text('open-no-scrim'));
    // Один pump только запускает переход маршрута: ModalBarrier появляется на
    // следующем кадре, поэтому прокручиваем анимацию открытия.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    final barriers = tester.widgetList<ModalBarrier>(find.byType(ModalBarrier));
    expect(barriers, isNotEmpty, reason: 'the dialog route must own a barrier');
    // Замысел теста: диалог не затемняет страницу. Flutter представляет это
    // по-разному — barrierColor может быть null или прозрачным цветом, —
    // поэтому проверяем именно отсутствие видимой заливки.
    expect(
      barriers.every((barrier) {
        final color = barrier.color;
        return color == null || color.alpha == 0;
      }),
      isTrue,
      reason: 'the barrier must not darken the page',
    );
  });

  testWidgets('lists Jorey and saves a pasted Jorey profile', (tester) async {
    AddConfigResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder:
              (context) => TextButton(
                onPressed:
                    () async => result = await showAddConfigDialog(context),
                child: const Text('open'),
              ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('CSQTT 2.1.9'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Jorey'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration?.hintText,
      'jorey://<base64url>',
    );

    final payload = base64Url
        .encode(
          utf8.encode(
            jsonEncode({
              'version': 1,
              'wss': '192.0.2.1:4141',
              'https': '192.0.2.1:4142',
              'tlsName': 'example.test',
              'seed': 'test-seed',
              'caPem': 'example certificate',
              'psk': List.filled(64, 'a').join(),
            }),
          ),
        )
        .replaceAll('=', '');
    final link = 'jorey://$payload';
    await tester.enterText(find.byType(TextField), link);
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(result?.protocol, 'Jorey');
    expect(result?.link, link);
  });

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.linux,
  ]) {
    testWidgets('cold add + protocol dialogs on ${platform.name}', (
      tester,
    ) async {
      final fast = platform == TargetPlatform.android;
      AddConfigResult? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder:
                (context) => TextButton(
                  onPressed:
                      () async => result = await showAddConfigDialog(context),
                  child: const Text('+'),
                ),
          ),
        ),
      );

      await tester.tap(find.text('+'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(ScaleTransition), findsWidgets);
      Iterable<BackdropFilter> activeBlur() => tester
          .widgetList<BackdropFilter>(find.byType(BackdropFilter))
          .where((filter) => filter.enabled);
      expect(activeBlur(), hasLength(fast ? 0 : 1));
      await tester.pumpAndSettle();
      expect(activeBlur(), hasLength(1));

      await tester.tap(find.text('CSQTT 2.1.9'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('ToTS'), findsOneWidget);
      expect(find.text('WDTToR'), findsNothing);
      expect(find.text('MRTT'), findsNothing);
      expect(activeBlur(), hasLength(fast ? 0 : 2));
      await tester.pumpAndSettle();
      expect(activeBlur(), hasLength(fast ? 1 : 2));

      await tester.tap(find.text('ToTS'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'tots://test');
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(result?.protocol, 'ToTS');
      expect(result?.link, 'tots://test');
    }, variant: TargetPlatformVariant({platform}));
  }
}
