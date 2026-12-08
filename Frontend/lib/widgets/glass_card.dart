// SPDX-License-Identifier: Apache-2.0

import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

class GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final double opacity;
  final double blur;
  final VoidCallback? onTap;

  const GlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.radius = 14,
    this.opacity = 0.07,
    this.blur = 16,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = SeasonPalette.fromContext(context);
    final borderRadius = BorderRadius.circular(radius);
    // Mobile GPUs otherwise re-filter the wallpaper and animated particles
    // under every moving card. Tint the surface instead on Android.
    final lightweight =
        !kIsWeb && Theme.of(context).platform == TargetPlatform.android;
    final topAlpha = ((lightweight ? 0.76 : 0.38) + opacity * 0.45)
        .clamp(0.0, lightweight ? 0.92 : 0.65);
    final bottomAlpha = ((lightweight ? 0.65 : 0.28) + opacity * 0.35)
        .clamp(0.0, lightweight ? 0.86 : 0.58);

    final decoration = BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          palette.surface.withOpacity(topAlpha),
          palette.background.withOpacity(bottomAlpha),
        ],
      ),
      borderRadius: borderRadius,
      border: Border.all(color: Colors.white.withOpacity(0.15), width: 1),
    );

    Widget content = Padding(padding: padding, child: child);

    if (onTap != null) {
      content = Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: borderRadius,
          hoverColor: Colors.white.withOpacity(0.06),
          splashColor: Colors.white.withOpacity(0.08),
          highlightColor: Colors.white.withOpacity(0.04),
          onTap: onTap,
          child: content,
        ),
      );
    }

    final surface = DecoratedBox(decoration: decoration, child: content);

    Widget body;
    if (lightweight || blur <= 0) {
      body = surface;
    } else {
      final filter = ImageFilter.blur(
        sigmaX: blur,
        sigmaY: blur,
        tileMode: TileMode.clamp,
      );
      body = BackdropGroup.of(context) == null
          ? BackdropFilter(filter: filter, child: surface)
          : BackdropFilter.grouped(filter: filter, child: surface);
    }

    return RepaintBoundary(
      child: ClipRRect(borderRadius: borderRadius, child: body),
    );
  }
}
