// SPDX-License-Identifier: Apache-2.0
//
// Backend watchdog: только НАБЛЮДАЕТ за /ping и отдаёт статус для баннера.
//
// Перезапуском backend на Android владеет единственный компонент —
// MainActivity (single-flight, startup grace, backoff). Dart сюда не лезет,
// чтобы два watchdog не перезапускали backend параллельно. На iOS
// восстановлением локального HTTP-слушателя владеет Runner AppDelegate.
//
// Статус `dead` выставляется только после нескольких подряд неудачных
// проверок и не раньше окончания startup grace: на холодном старте и при
// коротком сбое баннер «Backend offline» не мигает.

import 'dart:async';
import 'package:flutter/foundation.dart'
    show debugPrint, defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'state/providers.dart';

enum BackendStatus { unknown, alive, dead }

class BackendWatchdog extends StateNotifier<BackendStatus>
    with WidgetsBindingObserver {
  static const Duration _interval = Duration(seconds: 3);
  static const Duration _startupGrace = Duration(seconds: 20);
  static const int _failuresBeforeDead = 3;

  final Ref _ref;
  Timer? _timer;
  final Stopwatch _sinceStart = Stopwatch()..start();
  bool _checking = false;
  int _failures = 0;
  bool _active = true;
  int _generation = 0;
  final bool _observeLifecycle =
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  BackendWatchdog(this._ref) : super(BackendStatus.unknown) {
    if (_observeLifecycle) {
      final binding = WidgetsBinding.instance;
      binding.addObserver(this);
      _active = binding.lifecycleState == null ||
          binding.lifecycleState == AppLifecycleState.resumed;
    }
    if (_active) _startPolling();
  }

  void _startPolling() {
    _timer?.cancel();
    _timer = Timer.periodic(_interval, (_) => _tick());
    unawaited(_tick());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (!_observeLifecycle || active == _active) return;
    _active = active;
    _generation++;
    _timer?.cancel();
    _timer = null;
    if (active) {
      // Ignore stale checks from before suspension and recheck immediately.
      _failures = 0;
      if (_ref.read(apiClientProvider).isLocalhost &&
          this.state == BackendStatus.dead) {
        this.state = BackendStatus.unknown;
      }
      _startPolling();
    }
  }

  Future<void> _tick() async {
    if (!mounted || !_active || _checking) return;
    _checking = true;
    final generation = _generation;
    try {
      final alive = await _ref.read(apiClientProvider).ping();
      if (!mounted || !_active || generation != _generation) return;
      if (alive) {
        if (_failures > 0) debugPrint('[watchdog] backend reachable again');
        _failures = 0;
        if (state != BackendStatus.alive) state = BackendStatus.alive;
        return;
      }
      _failures++;
      final inGrace = _sinceStart.elapsed < _startupGrace;
      if (state == BackendStatus.alive || !inGrace) {
        if (_failures >= _failuresBeforeDead && state != BackendStatus.dead) {
          debugPrint('[watchdog] backend unreachable ($_failures checks)');
          state = BackendStatus.dead;
        }
      }
    } finally {
      _checking = false;
      // The old request may finish after resume. Start the new generation
      // now, rather than waiting three more seconds for the periodic timer.
      if (mounted && _active && generation != _generation) {
        unawaited(_tick());
      }
    }
  }

  @override
  void dispose() {
    if (_observeLifecycle) WidgetsBinding.instance.removeObserver(this);
    _generation++;
    _timer?.cancel();
    super.dispose();
  }
}

final backendWatchdogProvider =
    StateNotifierProvider<BackendWatchdog, BackendStatus>((ref) {
  return BackendWatchdog(ref);
});
