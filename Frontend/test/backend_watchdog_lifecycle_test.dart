import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lalune/api/api_client.dart';
import 'package:lalune/backend_watchdog.dart';
import 'package:lalune/state/providers.dart';

class _PingApi extends ApiClient {
  final probes = <Completer<bool>>[];

  @override
  Future<bool> ping() {
    final probe = Completer<bool>();
    probes.add(probe);
    return probe.future;
  }
}

void main() {
  testWidgets('iOS resumes immediately and ignores a pre-background result',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final api = _PingApi();
    final container = ProviderContainer(
      overrides: [apiClientProvider.overrideWithValue(api)],
    );
    final subscription = container.listen(
      backendWatchdogProvider, (_, __) {},
    );
    try {
      expect(api.probes.length, 1);
      api.probes.first.complete(true);
      await tester.pump();
      expect(container.read(backendWatchdogProvider), BackendStatus.alive);
      await tester.pump(const Duration(seconds: 3));
      expect(api.probes.length, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 2));
      expect(api.probes.length, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(api.probes.length, 2); // no duplicate in-flight probe
      api.probes[1].complete(false);
      await tester.pump();
      expect(api.probes.length, 3); // fresh query without waiting on timer
      expect(container.read(backendWatchdogProvider), BackendStatus.alive);
      api.probes[2].complete(true);
      await tester.pump();
      expect(container.read(backendWatchdogProvider), BackendStatus.alive);
    } finally {
      subscription.close();
      container.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('iOS rechecks on resume but still reports a lasting outage',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final api = _PingApi();
    final container = ProviderContainer(
      overrides: [apiClientProvider.overrideWithValue(api)],
    );
    final subscription = container.listen(backendWatchdogProvider, (_, __) {});
    try {
      api.probes.first.complete(true);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(api.probes.length, 2);
      for (var i = 1; i <= 3; i++) {
        api.probes[i].complete(false);
        await tester.pump();
        if (i < 3) await tester.pump(const Duration(seconds: 3));
      }
      expect(container.read(backendWatchdogProvider), BackendStatus.dead);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(container.read(backendWatchdogProvider), BackendStatus.unknown);
      api.probes.last.complete(true);
      await tester.pump();
      expect(container.read(backendWatchdogProvider), BackendStatus.alive);
    } finally {
      subscription.close();
      container.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
