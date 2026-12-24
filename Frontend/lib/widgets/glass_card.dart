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
    // under every moving card. Tint the surface instead on both mobile
    // platforms; iOS in particular was visibly sluggish while scrolling.
    final platform = Theme.of(context).platform;
    final lightweight =
        !kIsWeb &&
        (platform == TargetPlatform.android || platform == TargetPlatform.iOS);
    final decoration = glassSurfaceDecoration(
      palette: palette,
      radius: borderRadius,
      depth: opacity,
      isNavigation: false,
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
      body =
          BackdropGroup.of(context) == null
              ? BackdropFilter(filter: filter, child: surface)
              : BackdropFilter.grouped(filter: filter, child: surface);
    }

    return RepaintBoundary(
      child: ClipRRect(borderRadius: borderRadius, child: body),
    );
  }
}
