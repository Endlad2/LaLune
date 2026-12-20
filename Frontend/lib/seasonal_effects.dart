// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'theme/effect_budget.dart';

enum _Season { standard, christmas, halloween }

/// A decorative, non-interactive layer to place above the wallpaper and behind
/// the page content. This layer only repaints itself, not the surrounding UI.
class SeasonalEffects extends StatefulWidget {
  const SeasonalEffects({required this.season, super.key});

  final String season;

  @override
  State<SeasonalEffects> createState() => _SeasonalEffectsState();
}

class _SeasonalEffectsState extends State<SeasonalEffects>
    with WidgetsBindingObserver {
  static final _framePeriod = Duration(milliseconds: compactEffects ? 80 : 40);
  static const _pumpkinPeriod = Duration(seconds: 5);
  final _time = ValueNotifier<double>(0);
  final _seed = math.Random().nextInt(0x7fffffff);

  Timer? _frames;
  Timer? _pumpkins;
  late _Season _season;
  bool _enabled = false;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    _season = _parseSeason(widget.season);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
  }

  static _Season _parseSeason(String name) => switch (name.toLowerCase()) {
    'christmas' => _Season.christmas,
    'halloween' => _Season.halloween,
    _ => _Season.standard,
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _enabled =
        TickerMode.of(context) &&
        !(MediaQuery.maybeOf(context)?.disableAnimations ?? false);
    _syncTimers();
  }

  @override
  void didUpdateWidget(covariant SeasonalEffects oldWidget) {
    super.didUpdateWidget(oldWidget);
    final season = _parseSeason(widget.season);
    if (_season == season) return;
    _season = season;
    _stopTimers();
    _syncTimers();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncTimers();
  }

  void _stopTimers() {
    _frames?.cancel();
    _frames = null;
    _pumpkins?.cancel();
    _pumpkins = null;
  }

  void _syncTimers() {
    if (!_enabled || !_foreground) {
      _stopTimers();
      return;
    }
    if (_frames != null || _pumpkins != null) return;
    _time.value = 0;
    if (_season == _Season.halloween) {
      // Don't schedule animation frames during the gaps between pumpkins.
      _pumpkins = Timer.periodic(_pumpkinPeriod, (cycle) {
        _frames?.cancel();
        final start = cycle.tick * _pumpkinPeriod.inSeconds;
        _time.value = start.toDouble();
        _frames = Timer.periodic(_framePeriod, (frame) {
          final phase = _elapsedSeconds(frame);
          if (phase >= 1.8) {
            frame.cancel();
            _frames = null;
            _time.value = 0;
          } else {
            _time.value = start + phase;
          }
        });
      });
    } else {
      _frames = Timer.periodic(
        _framePeriod,
        (frame) => _time.value = _elapsedSeconds(frame),
      );
    }
  }

  double _elapsedSeconds(Timer frame) =>
      frame.tick * _framePeriod.inMilliseconds / Duration.millisecondsPerSecond;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopTimers();
    _time.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_enabled) return const SizedBox.expand();
    return IgnorePointer(
      child: ExcludeSemantics(
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _SeasonPainter(_season, _time, _seed),
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
  }
}

class _SeasonPainter extends CustomPainter {
  _SeasonPainter(this.season, this.time, this.seed) : super(repaint: time) {
    final random = math.Random(seed);
    _particles = List.generate(
      season == _Season.christmas
          ? 52
          : season == _Season.standard
          ? 36
          : 0,
      (_) => (
        x: random.nextDouble(),
        y: random.nextDouble(),
        scale: random.nextDouble(),
        phase: random.nextDouble() * 2 * math.pi,
      ),
      growable: false,
    );
  }

  final _Season season;
  final ValueNotifier<double> time;
  final int seed;
  final _paint = Paint();
  late final List<({double x, double y, double scale, double phase})>
  _particles;
  int _pumpkinCycle = -1;
  double _pumpkinX = 0;
  double _pumpkinY = 0;

  Color _white(double alpha) =>
      const Color(0xffedf5ff).withValues(alpha: alpha);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final t = time.value;
    switch (season) {
      case _Season.standard:
        _paintStars(canvas, size, t);
      case _Season.christmas:
        _paintSnow(canvas, size, t);
      case _Season.halloween:
        if (t >= 5) _paintPumpkin(canvas, size, t);
    }
  }

  int _particleCount(Size size, int minimum) =>
      (size.width * size.height / 11500)
          .round()
          .clamp(minimum, _particles.length)
          .toInt();

  void _paintStars(Canvas canvas, Size size, double t) {
    final count = _particleCount(size, 13);
    for (var i = 0; i < count; i++) {
      final star = _particles[i];
      final flicker = (1 + math.sin(star.phase + t * (0.7 + star.scale))) / 2;
      final intensity = flicker * flicker;
      final position = Offset(star.x * size.width, star.y * size.height);
      _paint
        ..color = _white(0.10 + 0.52 * intensity)
        ..strokeWidth = 0.55;
      canvas.drawCircle(position, 0.55 + star.scale * 0.75, _paint);
      if (intensity > 0.55 && i % 3 == 0) {
        final reach = 1.2 + intensity * 2;
        canvas.drawLine(
          position.translate(-reach, 0),
          position.translate(reach, 0),
          _paint,
        );
        canvas.drawLine(
          position.translate(0, -reach),
          position.translate(0, reach),
          _paint,
        );
      }
    }
  }

  void _paintSnow(Canvas canvas, Size size, double t) {
    final count = _particleCount(size, 18);
    final height = size.height + 8;
    for (var i = 0; i < count; i++) {
      final flake = _particles[i];
      final y = (flake.y * height + t * (13 + 21 * flake.scale)) % height;
      final drift = math.sin(flake.phase + t * 0.65) * (4 + 8 * flake.scale);
      final x = (flake.x * size.width + drift + size.width) % size.width;
      _paint.color = _white(0.25 + 0.46 * flake.scale);
      canvas.drawCircle(Offset(x, y - 4), 0.65 + 1.55 * flake.scale, _paint);
    }
  }

  void _paintPumpkin(Canvas canvas, Size size, double t) {
    final phase = t % 5;
    final opacity = math
        .min(
          (phase / 0.25).clamp(0.0, 1.0),
          ((1.8 - phase) / 0.55).clamp(0.0, 1.0),
        )
        .toDouble();
    if (opacity <= 0) return;
    final cycle = (t / 5).floor();
    if (cycle != _pumpkinCycle) {
      final random = math.Random(seed ^ cycle);
      _pumpkinX = 0.09 + 0.82 * random.nextDouble();
      _pumpkinY = 0.13 + 0.69 * random.nextDouble();
      _pumpkinCycle = cycle;
    }

    canvas.save();
    canvas.translate(size.width * _pumpkinX, size.height * _pumpkinY);
    _paint.color = const Color(0xff795031).withValues(alpha: opacity);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-0.9, -7, 2.2, 4),
        const Radius.circular(0.7),
      ),
      _paint,
    );
    _paint.color = const Color(0xffbc4813).withValues(alpha: opacity);
    canvas.drawOval(const Rect.fromLTWH(-8.2, -4.5, 16.4, 9.5), _paint);
    _paint.color = const Color(0xffed721c).withValues(alpha: opacity);
    canvas.drawOval(const Rect.fromLTWH(-5, -4.7, 10, 9.9), _paint);

    // Flat translucent rings give the eyes a glow without a blur shader.
    for (final dx in const [-2.7, 2.7]) {
      final center = Offset(dx, -0.75);
      _paint.color = const Color(0xffffb435).withValues(alpha: 0.30 * opacity);
      canvas.drawCircle(center, 3.2, _paint);
      _paint.color = const Color(0xffffd66b).withValues(alpha: 0.55 * opacity);
      canvas.drawCircle(center, 2, _paint);
      _paint.color = const Color(0xfffff5b0).withValues(alpha: opacity);
      canvas.drawPath(
        Path()
          ..moveTo(dx, -2.35)
          ..lineTo(dx - 1.4, 0.2)
          ..lineTo(dx + 1.4, 0.2)
          ..close(),
        _paint,
      );
    }
    _paint.color = const Color(0xff672a16).withValues(alpha: opacity);
    canvas.drawArc(
      const Rect.fromLTWH(-3.2, 0.0, 6.4, 3.6),
      0.2,
      math.pi - 0.4,
      false,
      _paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.85,
    );
    _paint.style = PaintingStyle.fill;
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _SeasonPainter oldDelegate) =>
      oldDelegate.season != season ||
      oldDelegate.time != time ||
      oldDelegate.seed != seed;
}
