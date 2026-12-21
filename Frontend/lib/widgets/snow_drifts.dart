// SPDX-License-Identifier: Apache-2.0
import 'dart:async';
import '../theme/effect_budget.dart';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:sensors_plus/sensors_plus.dart';
import '../theme/seasonal_theme.dart';

class SnowSurfaces {
  final moon = GlobalKey(), traffic = GlobalKey(), profiles = GlobalKey();
}

class SnowDrifts extends StatefulWidget {
  const SnowDrifts({super.key, required this.surfaces, required this.child});
  final SnowSurfaces surfaces;
  final Widget child;
  @override
  State<SnowDrifts> createState() => _SnowDriftsState();
}

class _SnowDriftsState extends State<SnowDrifts> with WidgetsBindingObserver {
  final _field = _Field();
  final _viewport = GlobalKey();
  Timer? _timer;
  StreamSubscription<UserAccelerometerEvent>? _motion;
  bool _enabled = false;
  bool _mobile = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final theme = SeasonalTheme.maybeOf(context);
    final platform = Theme.of(context).platform;
    _mobile =
        platform == TargetPlatform.android || platform == TargetPlatform.iOS;
    _field.limit = 3 * (_mobile ? 160 : 96) / 25.4;
    _enabled =
        theme?.season == LaLuneSeason.christmas &&
        theme!.drifts &&
        TickerMode.valuesOf(context).enabled &&
        !MediaQuery.disableAnimationsOf(context);
    _sync(WidgetsBinding.instance.lifecycleState);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _sync(state);

  void _sync(AppLifecycleState? state) {
    if (!_enabled || (state != null && state != AppLifecycleState.resumed)) {
      _stop();
      return;
    }
    if (_timer != null) return;
    _timer = Timer.periodic(Duration(milliseconds: _Field.frameMs), (_) {
      final box = _viewport.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      Rect? bounds(GlobalKey key) {
        final target = key.currentContext?.findRenderObject() as RenderBox?;
        if (target == null || !target.attached || !target.hasSize) return null;
        return target.localToGlobal(Offset.zero, ancestor: box) & target.size;
      }

      final s = widget.surfaces;
      _field.step(
        box.size,
        bounds(s.moon),
        bounds(s.traffic),
        bounds(s.profiles),
      );
    });
    if (!_mobile) return;
    // Require three strong, alternating impulses within a single shake.
    var last = Duration.zero;
    var count = 0;
    var axis = -1;
    var sign = 0.0;
    var cooldown = Duration.zero;
    const period = Duration(milliseconds: 20);
    final events =
        Theme.of(context).platform == TargetPlatform.android
            ? _linearMotion(period)
            : userAccelerometerEventStream(samplingPeriod: period);
    _motion = events.listen(
      (e) {
        final now = Duration(microseconds: e.timestamp.microsecondsSinceEpoch);
        if (now < cooldown) return;
        final xyz = [e.x, e.y, e.z];
        if ((now - last).inMilliseconds > 280) count = 0;
        if (count == 0) {
          axis = 0;
          for (var i = 1; i < 3; i++) {
            if (xyz[i].abs() > xyz[axis].abs()) axis = i;
          }
        }
        final a = xyz[axis];
        if (a.abs() < 12 ||
            (count > 0 &&
                (a.sign == sign || (now - last).inMilliseconds < 55))) {
          return;
        }
        sign = a.sign;
        last = now;
        if (++count >= 3) {
          _field.clear();
          cooldown = now + const Duration(milliseconds: 1200);
          count = 0;
        }
      },
      onError: (Object error) {
        debugPrint('Motion unavailable: $error');
      },
      cancelOnError: true,
    );
  }

  // Some devices (e.g. Galaxy J5) expose only TYPE_ACCELEROMETER.
  // Estimate gravity independently for each stream, including after resume.
  Stream<UserAccelerometerEvent> _linearMotion(Duration period) {
    DateTime? last;
    double gx = 0, gy = 0, gz = 0;
    return accelerometerEventStream(samplingPeriod: period).map((e) {
      final dt =
          last == null ? 0 : e.timestamp.difference(last!).inMicroseconds;
      last = e.timestamp;
      if (dt <= 0 || dt > 350000) {
        gx = e.x;
        gy = e.y;
        gz = e.z;
      } else {
        // Time constant 250 ms, independent of actual sensor frequency.
        final weight = dt / (250000 + dt);
        gx += weight * (e.x - gx);
        gy += weight * (e.y - gy);
        gz += weight * (e.z - gz);
      }
      return UserAccelerometerEvent(e.x - gx, e.y - gy, e.z - gz, e.timestamp);
    });
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    _motion?.cancel();
    _motion = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    _field.dispose();
    super.dispose();
  }

  void _sweep(PointerEvent e) {
    if (e.kind == PointerDeviceKind.mouse && e.delta != Offset.zero) {
      _field.clear(e.localPosition, e.localDelta);
    }
  }

  @override
  Widget build(BuildContext context) => Listener(
    key: _viewport,
    behavior: HitTestBehavior.translucent,
    onPointerHover: _enabled ? _sweep : null,
    onPointerMove: _enabled ? _sweep : null,
    child: Stack(
      fit: StackFit.expand,
      children: [
        _SnowScope(field: _enabled ? _field : null, child: widget.child),
        if (_enabled)
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(painter: _SnowPainter(_field)),
              ),
            ),
          ),
      ],
    ),
  );
}

class _Flake {
  _Flake(this.x, this.y, this.vx, this.vy, this.r, {this.loose = false})
    : wind = vx;
  double x, y, vx, vy;
  final double wind;
  double? arc;
  Offset? contactCenter;
  final double r;
  final bool loose;
}

class _SnowScope extends InheritedWidget {
  const _SnowScope({required this.field, required super.child});
  final _Field? field;
  @override
  bool updateShouldNotify(_SnowScope old) => field != old.field;
}

// The bank shares the card's scroll transform. Only falling particles use
// viewport coordinates, so a slow simulation cannot delay the bank.
class SnowCard extends StatelessWidget {
  const SnowCard.traffic({required this.child, super.key}) : index = 0;
  const SnowCard.profiles({required this.child, super.key}) : index = 1;
  final Widget child;
  final int index;
  @override
  Widget build(BuildContext context) {
    final field =
        context.dependOnInheritedWidgetOfExactType<_SnowScope>()?.field;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        child,
        if (field != null)
          Positioned(
            left: 0,
            right: 0,
            height: field.limit,
            top: -field.limit,
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(painter: _BankPainter(field.banks[index])),
              ),
            ),
          ),
      ],
    );
  }
}

class _Bank extends ChangeNotifier {
  _Bank(int seed) {
    // Stable overlapping mounds, tapered to meet the rounded card corners.
    final rng = math.Random(seed);
    for (var n = 0; n < 7; n++) {
      final center = (n + .18 + rng.nextDouble() * .64) / 7;
      final width = .032 + rng.nextDouble() * .046;
      final height = .36 + rng.nextDouble() * .64;
      for (var i = 0; i < count; i++) {
        final u = i / (count - 1);
        final dx = (u - center) / width;
        profile[i] += height * math.exp(-.5 * dx * dx);
      }
    }
    final peak = profile.reduce(math.max);
    for (var i = 0; i < count; i++) {
      final edge = math.min(1.0, math.min(i, count - 1 - i) / 6);
      final taper = math.sqrt(edge * (2 - edge));
      profile[i] =
          taper *
          (.13 + .83 * profile[i] / peak + .035 * math.sin(i * .72 + seed));
    }
  }

  static const count = 90;
  final profile = List.filled(count, 0.0);
  bool dirty = false;
  void flush() {
    if (!dirty) return;
    dirty = false;
    notifyListeners();
  }

  Rect? rect;
  final heights = List.filled(count, 0.0);
  double get pitch => (rect!.width - 32) / (heights.length - 1);
  Offset point(int i) =>
      Offset(rect!.left + 16 + i * pitch, rect!.top - heights[i]);
  void land(int i, double limit) {
    // Spread each deposit, letting excess spill into neighbouring cells.
    for (
      int j = math.max(0, i - 3);
      j <= math.min(heights.length - 1, i + 3);
      j++
    ) {
      final before = heights[j];
      heights[j] = math.min(
        limit * profile[j],
        heights[j] + (4 - (i - j).abs()) * .35,
      );
      if (before != heights[j]) dirty = true;
    }
  }
}

class _Field extends ChangeNotifier {
  final random = math.Random();
  final flakes = <_Flake>[];
  final banks = [_Bank(17), _Bank(93)];
  double limit = 0;
  static final frameMs = compactEffects ? 64 : 40;
  static final dt = frameMs / 1000;

  @override
  void dispose() {
    for (final bank in banks) {
      bank.dispose();
    }
    super.dispose();
  }

  void clear([Offset? to, Offset delta = Offset.zero]) {
    for (final b in banks) {
      if (b.rect == null) continue;
      for (var i = 0; i < b.heights.length; i++) {
        if (b.heights[i] == 0) continue;
        final p = b.point(i) + Offset(0, b.heights[i] / 2);
        if (to != null) {
          final d = to - p;
          final t = ((d.dx * delta.dx + d.dy * delta.dy) /
                  math.max(.001, delta.distanceSquared))
              .clamp(0.0, 1.0);
          if ((d - delta * t).distance > 19) continue;
        }
        b.heights[i] = 0;
        b.dirty = true;
        if (flakes.length < (compactEffects ? 60 : 260)) {
          flakes.add(
            _Flake(
              p.dx,
              p.dy,
              random.nextDouble() * 140 - 70 + delta.dx.clamp(-60, 60),
              -40 - random.nextDouble() * 85,
              1.4,
              loose: true,
            ),
          );
        }
      }
    }
    for (final bank in banks) {
      bank.flush();
    }
    notifyListeners();
  }

  void step(Size size, Rect? moon, Rect? traffic, Rect? profiles) {
    if (size.isEmpty) return;
    banks[0].rect = traffic;
    banks[1].rect = profiles;
    final target =
        compactEffects
            ? 23
            : (size.width * size.height / 4900).round().clamp(36, 135);
    while (flakes.length < target) {
      final y =
          flakes.isEmpty || !initialized
              ? random.nextDouble() * size.height
              : -2.0;
      flakes.add(
        _Flake(
          random.nextDouble() * size.width,
          y,
          random.nextDouble() * 16 - 8,
          22 + random.nextDouble() * 24,
          .7 + random.nextDouble() * 1.1,
        ),
      );
    }
    initialized = true;
    flakes.removeWhere((f) {
      if (!f.loose) {
        // Relax back to the original breeze after leaving a surface.
        f.vx += (f.wind - f.vx) * .22;
      }
      final old = f.y;
      f.vy = math.min(f.loose ? 300.0 : 65.0, f.vy + dt * (f.loose ? 390 : 18));
      f.y += f.vy * dt;
      f.x += f.vx * dt;
      if (f.y > size.height + 3 || f.x < 0 || f.x > size.width) return true;
      if (f.loose) return false;
      if (moon == null || f.contactCenter != moon.center) f.arc = null;
      // Small distant flakes pass behind the ring and fill the middle.
      if (f.r > 1.15 && moon != null && moon.shortestSide > 0) {
        final radius = moon.shortestSide / 2 + f.r;
        final dx = f.x - moon.center.dx;
        if (f.arc == null && dx.abs() < radius) {
          final edge = moon.center.dy - math.sqrt(radius * radius - dx * dx);
          if (old <= edge && f.y >= edge) {
            f.arc = math.asin(dx / radius);
            f.contactCenter = moon.center;
          }
        }
        final angle = f.arc;
        if (angle != null) {
          // Tangential speed grows down the slope. At the equator the
          // tangent is vertical, so there is no sideways launch.
          final direction = angle < 0 ? -1.0 : 1.0;
          final speed = 12 + 35 * math.sin(angle.abs());
          final next = math.min(math.pi / 2, angle.abs() + speed * dt / radius);
          f.x = moon.center.dx + direction * radius * math.sin(next);
          f.y = moon.center.dy - radius * math.cos(next);
          f.vx = direction * speed * math.cos(next);
          f.vy = speed * math.sin(next);
          f.arc = next >= math.pi / 2 ? null : direction * next;
          return false;
        }
      }
      for (final b in banks) {
        final rect = b.rect;
        if (rect == null ||
            rect.width <= 32 ||
            rect.top < 0 ||
            rect.top > size.height) {
          continue;
        }
        final x = f.x - rect.left;
        if (x < 0 || x > rect.width) continue;
        final side = math.min(x, rect.width - x);
        if (side < 16) {
          final edge =
              rect.top + 16 - math.sqrt(256 - (16 - side) * (16 - side));
          final before = x - f.vx * dt;
          final d = (16 - math.min(before, rect.width - before)).clamp(0, 16);
          final previousEdge = rect.top + 16 - math.sqrt(256 - d * d);
          if (old <= previousEdge + .5 && f.y >= previousEdge) {
            f.y = edge;
            f.vx = (x < 16 ? -1 : 1) * 32;
            f.vy = 0;
          }
          continue;
        }
        final i = ((x - 16) / b.pitch).round().clamp(0, b.heights.length - 1);
        final edge = rect.top - b.heights[i];
        // Some flakes travel behind the upper card and reach the lower one.
        if (old <= edge &&
            f.y >= edge &&
            (b != banks.first || random.nextBool())) {
          b.land(i, limit);
          return true;
        }
      }
      return false;
    });
    for (final bank in banks) {
      bank.flush();
    }
    notifyListeners();
  }

  bool initialized = false;
}

class _SnowPainter extends CustomPainter {
  _SnowPainter(this.field) : super(repaint: field);
  final _Field field;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    final paint = Paint()..color = const Color(0xBFFFFFFF);
    for (final f in field.flakes) {
      canvas.drawCircle(Offset(f.x, f.y), f.r, paint);
    }
  }

  @override
  bool shouldRepaint(_SnowPainter old) => field != old.field;
}

class _BankPainter extends CustomPainter {
  _BankPainter(this.b) : super(repaint: b);
  final _Bank b;
  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 32 || size.isEmpty) return;
    final r = Offset.zero & size;
    final pitch = (size.width - 32) / (b.heights.length - 1);
    Offset point(int i) => Offset(16 + i * pitch, size.height - b.heights[i]);
    final paint = Paint();
    final path = Path()..moveTo(r.left + 16, r.bottom);
    for (int i = 0; i < b.heights.length - 1; i++) {
      final a = point(i), next = point(i + 1);
      path.quadraticBezierTo(
        a.dx,
        a.dy,
        (a.dx + next.dx) / 2,
        (a.dy + next.dy) / 2,
      );
    }
    path.lineTo(r.right - 16, r.bottom);
    final crest = Path.from(path);
    path.close();
    paint.shader = const LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [Colors.white, Color(0xFFF3FAFF), Color(0xE2B1D7ED)],
      stops: [0, .62, 1],
    ).createShader(Rect.fromLTWH(r.left, 0, r.width, size.height));
    canvas.drawPath(path, paint);
    canvas.save();
    canvas.clipPath(path);
    canvas.drawPath(
      crest,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4
        ..color = const Color(0xEFFFFFFF),
    );
    if (compactEffects) {
      canvas.restore();
      return;
    }
    final glint = Paint()..color = const Color(0x99FFFFFF);
    for (var i = 3; i < b.heights.length; i += 4) {
      if (b.heights[i] < 4) continue;
      final top = point(i);
      canvas.drawCircle(
        top + Offset(0, 1.8 + (i % 5) * .49),
        i % 3 == 0 ? 0.72 : 0.46,
        glint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BankPainter old) => b != old.b;
}
