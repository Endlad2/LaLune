import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/widgets/glass_card.dart';
import 'package:lalune/widgets/glass_dialog.dart';
import 'package:lalune/widgets/navbar.dart';
import 'package:lalune/widgets/point_dialog.dart';

void main() {
  testWidgets(
    'Android cards stay tinted and navigation uses one bounded blur',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: Scaffold(
            body: Column(
              children: [
                const GlassCard(child: Text('Card')),
                NavBar(currentIndex: 0, onSelect: (_) {}),
              ],
            ),
          ),
        ),
      );

      expect(
        find.descendant(
          of: find.byType(GlassCard),
          matching: find.byType(BackdropFilter),
        ),
        findsNothing,
      );
      final navBlur = tester.widget<BackdropFilter>(
        find.descendant(
          of: find.byType(NavBar),
          matching: find.byType(BackdropFilter),
        ),
      );
      expect(navBlur.enabled, isTrue);
      expect(find.byType(BackdropFilter), findsOneWidget);
    },
  );

  testWidgets('the Android navbar never double-filters under a modal', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: Scaffold(
          body: Builder(
            builder:
                (context) => Column(
                  children: [
                    TextButton(
                      onPressed:
                          () => showPointDialog<void>(
                            context: context,
                            builder:
                                (_) => const GlassAlertDialog(
                                  title: Text('Dialog'),
                                ),
                          ),
                      child: const Text('Open'),
                    ),
                    NavBar(currentIndex: 0, onSelect: (_) {}),
                  ],
                ),
          ),
        ),
      ),
    );
    final nav = find.descendant(
      of: find.byType(NavBar, skipOffstage: false),
      matching: find.byType(BackdropFilter, skipOffstage: false),
      skipOffstage: false,
    );
    expect(tester.widget<BackdropFilter>(nav).enabled, isTrue);
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.widget<BackdropFilter>(nav).enabled, isFalse);
    await tester.pumpAndSettle();
    expect(tester.widget<BackdropFilter>(nav).enabled, isFalse);
    final filters = tester.widgetList<BackdropFilter>(
      find.byType(BackdropFilter),
    );
    expect(filters.where((filter) => filter.enabled), hasLength(1));
  });

  testWidgets('cards share a blur only inside an explicit group', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.linux),
        home: Scaffold(
          body: Column(
            children: [
              BackdropGroup(
                child: const Column(
                  children: [
                    GlassCard(child: Text('First')),
                    GlassCard(child: Text('Second')),
                  ],
                ),
              ),
              const GlassCard(child: Text('Independent')),
            ],
          ),
        ),
      ),
    );

    final filters = find.byType(BackdropFilter);
    final first = tester.renderObject<RenderBackdropFilter>(filters.at(0));
    final second = tester.renderObject<RenderBackdropFilter>(filters.at(1));
    final independent = tester.renderObject<RenderBackdropFilter>(
      filters.at(2),
    );
    expect(first.backdropKey, isNotNull);
    expect(second.backdropKey, same(first.backdropKey));
    expect(independent.backdropKey, isNull);
  });

  testWidgets('modal glass stays independent from the app backdrop group', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BackdropGroup(
            child: const GlassAlertDialog(
              title: Text('Modal'),
              content: Text('Content'),
            ),
          ),
        ),
      ),
    );

    final filter = tester.renderObject<RenderBackdropFilter>(
      find.descendant(
        of: find.byType(GlassAlertDialog),
        matching: find.byType(BackdropFilter),
      ),
    );
    expect(filter.backdropKey, isNull);
  });
}
