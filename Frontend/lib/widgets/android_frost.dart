// SPDX-License-Identifier: Apache-2.0

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

bool usesAndroidFrost(BuildContext context) =>
    !kIsWeb && Theme.of(context).platform == TargetPlatform.android;

/// Callers clip to the surface. Only the current, fully revealed route uses
/// blur, so swipes keep tinted cards and stacked dialogs never double-filter.
class AndroidFrost extends StatefulWidget {
  const AndroidFrost({super.key, required this.child});

  final Widget child;

  @override
  State<AndroidFrost> createState() => _AndroidFrostState();
}

class _AndroidFrostState extends State<AndroidFrost> {
  static Future<ui.FragmentProgram?>? _program;
  static final _fallback = ui.ImageFilter.blur(
    sigmaX: 4,
    sigmaY: 4,
    tileMode: ui.TileMode.clamp,
  );

  Animation<double>? _transition;
  ui.FragmentShader? _shader;
  ui.ImageFilter? _filter;
  double? _step;

  static Future<ui.FragmentProgram?> _loadProgram() async {
    try {
      return await ui.FragmentProgram.fromAsset('shaders/glass_backdrop.frag');
    } catch (error) {
      debugPrint('Glass backdrop shader unavailable: $error');
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    if (ui.ImageFilter.isShaderFilterSupported) {
      _loadFilter();
    }
  }

  Future<void> _loadFilter() async {
    final program = await (_program ??= _loadProgram());
    if (!mounted || program == null) return;
    final shader = program.fragmentShader();
    try {
      final filter = ui.ImageFilter.shader(shader);
      setState(() {
        _shader = shader;
        _filter = filter;
      });
    } catch (error) {
      shader.dispose();
      debugPrint('Glass backdrop filter unavailable: $error');
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final transition = ModalRoute.of(context)?.animation;
    if (!identical(transition, _transition)) {
      _transition?.removeStatusListener(_onTransition);
      _transition = transition;
      _transition?.addStatusListener(_onTransition);
    }
  }

  void _onTransition(AnimationStatus _) => setState(() {});

  @override
  void dispose() {
    _transition?.removeStatusListener(_onTransition);
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final stable =
        (_transition?.isCompleted ?? true) &&
        (ModalRoute.isCurrentOf(context) ?? true);

    // Scale sampling with display density, but put a hard upper bound on the
    // kernel. Reuse the native shader/filter rather than allocating per frame.
    final shader = _shader;
    if (shader != null) {
      final step = (MediaQuery.devicePixelRatioOf(context) * 3.5).clamp(
        3.5,
        12.0,
      );
      if (_step != step) {
        shader.setFloat(2, step);
        _step = step;
      }
    }
    return BackdropFilter(
      enabled: stable,
      filter: _filter ?? _fallback,
      child: widget.child,
    );
  }
}
