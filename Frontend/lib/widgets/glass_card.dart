// SPDX-License-Identifier: Apache-2.0

import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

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
    final borderRadius = BorderRadius.circular(radius);
    final topAlpha = (0.38 + opacity * 0.45).clamp(0.0, 0.65);
    final bottomAlpha = (0.28 + opacity * 0.35).clamp(0.0, 0.58);

    final decoration = BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          const Color(0xFF0B2118).withOpacity(topAlpha),
          const Color(0xFF07160F).withOpacity(bottomAlpha),
        ],
      ),
      borderRadius: borderRadius,
    );

    Widget content = Padding(
      padding: padding,
      child: child,
    );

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

    final surface = CustomPaint(
      foregroundPainter: GlassRimPainter(radius),
      child: DecoratedBox(decoration: decoration, child: content),
    );

    final effectiveBlur =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android && blur > 14
            ? 14.0
            : blur;

    Widget body;
    if (effectiveBlur <= 0) {
      body = surface;
    } else {
      final filter = ImageFilter.blur(
        sigmaX: effectiveBlur,
        sigmaY: effectiveBlur,
        tileMode: TileMode.clamp,
      );
      body = BackdropGroup.of(context) == null
          ? BackdropFilter(filter: filter, child: surface)
          : BackdropFilter.grouped(filter: filter, child: surface);
    }

    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: borderRadius,
        child: body,
      ),
    );
  }
}

/// A soft highlight on the upper edge of an existing glass surface.
class GlassRimPainter extends CustomPainter {
  const GlassRimPainter(this.radius);

  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final rim = RRect.fromRectAndRadius(bounds, Radius.circular(radius));
    final paint =
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..shader = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0x55FFFFFF), Color(0x16FFFFFF), Color(0x2BBBDDD2)],
            stops: [0, 0.52, 1],
          ).createShader(bounds);
    canvas.drawRRect(rim.deflate(0.5), paint);
  }

  @override
  bool shouldRepaint(GlassRimPainter oldDelegate) =>
      oldDelegate.radius != radius;
}
