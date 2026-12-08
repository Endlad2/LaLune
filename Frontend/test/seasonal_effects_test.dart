// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/seasonal_effects.dart';

Widget _layer(String season, {bool reducedMotion = false}) {
  return MediaQuery(
    data: MediaQueryData(disableAnimations: reducedMotion),
    child: SeasonalEffects(season: season),
  );
}

CustomPainter _painter(WidgetTester tester) {
  final view = find.descendant(
    of: find.byType(SeasonalEffects),
    matching: find.byType(CustomPaint),
  );
  return tester.widget<CustomPaint>(view).painter!;
}

void main() {
  testWidgets('Halloween is idle before and between pumpkin flashes', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(_layer('halloween'));
    var repaints = 0;
    _painter(tester).addListener(() => repaints++);

    await tester.pump(const Duration(milliseconds: 4900));
    expect(repaints, 0);
    await tester.pump(const Duration(milliseconds: 200));
    expect(repaints, greaterThan(0));
    await tester.pump(const Duration(seconds: 2));
    final afterFade = repaints;
    await tester.pump(const Duration(seconds: 2));
    expect(repaints, afterFade);
    await tester.pump(const Duration(seconds: 1));
    expect(repaints, greaterThan(afterFade));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('respect reduced motion and stop after unmounting', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(_layer('Christmas', reducedMotion: true));
    expect(find.byType(CustomPaint), findsNothing);

    await tester.pumpWidget(_layer('Christmas'));
    var repaints = 0;
    _painter(tester).addListener(() => repaints++);
    await tester.pump(const Duration(milliseconds: 120));
    expect(repaints, greaterThan(0));
    final beforeUnmount = repaints;

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    expect(repaints, beforeUnmount);
  });
}
