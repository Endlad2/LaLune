// SPDX-License-Identifier: Apache-2.0

import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import 'android_frost.dart';

double _dialogBlurSigma() {
  if (kIsWeb) return 14.0;
  // iOS ProMotion still struggles with a large backdrop blur over live
  // content (especially the camera preview). Keep dialogs light there.
  if (defaultTargetPlatform == TargetPlatform.iOS) return 10.0;
  return defaultTargetPlatform == TargetPlatform.android ? 16.0 : 18.0;
}

BoxDecoration _dialogGlassDecoration(
  BorderRadius borderRadius,
  Color? requested,
  SeasonPalette palette, {
  required bool blurBackdrop,
  required bool android,
}) {
  final tint = requested ?? palette.surface;
  final opacity = blurBackdrop ? (android ? 0.60 : 0.55) : 0.86;
  return BoxDecoration(
    borderRadius: borderRadius,
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      stops: const [0, 0.25, 0.75, 1],
      colors: [
        Color.alphaBlend(const Color(0x33FFFFFF), tint).withOpacity(opacity),
        tint.withOpacity(opacity),
        palette.background.withOpacity(opacity + 0.08),
        Color.alphaBlend(
          palette.highlight.withOpacity(0.13),
          palette.background,
        ).withOpacity(opacity + 0.08),
      ],
    ),
    border: Border.all(color: const Color(0x52FFFFFF)),
  );
}

Widget _glassLayer(
  BuildContext context, {
  required Widget child,
  required BorderRadius borderRadius,
  Color? backgroundColor,
  bool blurBackdrop = true,
}) {
  final android = usesAndroidFrost(context);
  final surface = DecoratedBox(
    decoration: _dialogGlassDecoration(
      borderRadius,
      backgroundColor,
      SeasonPalette.fromContext(context),
      blurBackdrop: blurBackdrop,
      android: android,
    ),
    child: child,
  );
  final Widget panel;
  if (android && blurBackdrop) {
    panel = AndroidFrost(child: surface);
  } else if (blurBackdrop) {
    final blur = _dialogBlurSigma();
    panel = BackdropFilter(
      filter: ImageFilter.blur(
        sigmaX: blur,
        sigmaY: blur,
        tileMode: TileMode.clamp,
      ),
      child: surface,
    );
  } else {
    panel = surface;
  }
  return RepaintBoundary(
    child: ClipRRect(borderRadius: borderRadius, child: panel),
  );
}

/// AlertDialog with a translucent frosted-glass surface.
class GlassAlertDialog extends StatelessWidget {
  final Widget? title;
  final Widget? content;
  final List<Widget>? actions;
  final EdgeInsetsGeometry? titlePadding;
  final EdgeInsetsGeometry? contentPadding;
  final EdgeInsetsGeometry? actionsPadding;
  final MainAxisAlignment? actionsAlignment;
  final OverflowBarAlignment? actionsOverflowAlignment;
  final VerticalDirection? actionsOverflowDirection;
  final double? actionsOverflowButtonSpacing;
  final EdgeInsets? insetPadding;
  final ShapeBorder? shape;
  final Color? backgroundColor;
  final bool scrollable;
  final bool blurBackdrop;

  const GlassAlertDialog({
    super.key,
    this.title,
    this.content,
    this.actions,
    this.titlePadding,
    this.contentPadding,
    this.actionsPadding,
    this.actionsAlignment,
    this.actionsOverflowAlignment,
    this.actionsOverflowDirection,
    this.actionsOverflowButtonSpacing,
    this.insetPadding,
    this.shape,
    this.backgroundColor,
    this.scrollable = false,
    this.blurBackdrop = true,
  });

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(24);
    final theme = Theme.of(context);

    Widget? titleWidget;
    if (title != null) {
      titleWidget = Padding(
        padding: titlePadding ?? const EdgeInsets.fromLTRB(22, 20, 22, 10),
        child: DefaultTextStyle(
          style: (theme.textTheme.titleLarge ?? const TextStyle()).copyWith(
            color: const Color(0xFFF7FBF8),
            fontSize: 20,
            fontWeight: FontWeight.w700,
          ),
          child: title!,
        ),
      );
    }

    Widget? contentWidget;
    if (content != null) {
      final padded = Padding(
        padding: contentPadding ?? const EdgeInsets.fromLTRB(22, 8, 22, 18),
        child: DefaultTextStyle(
          style: (theme.textTheme.bodyMedium ?? const TextStyle()).copyWith(
            color: const Color(0xFFF7FBF8),
          ),
          child: content!,
        ),
      );
      contentWidget = Flexible(
        child: scrollable ? SingleChildScrollView(child: padded) : padded,
      );
    }

    Widget? actionsWidget;
    if (actions != null && actions!.isNotEmpty) {
      actionsWidget = Padding(
        padding: actionsPadding ?? const EdgeInsets.fromLTRB(16, 4, 16, 16),
        child: OverflowBar(
          alignment: actionsAlignment ?? MainAxisAlignment.end,
          overflowAlignment:
              actionsOverflowAlignment ?? OverflowBarAlignment.end,
          overflowDirection: actionsOverflowDirection ?? VerticalDirection.down,
          spacing: 8,
          overflowSpacing: actionsOverflowButtonSpacing ?? 8,
          children: actions!,
        ),
      );
    }

    return Dialog(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.transparent,
      insetPadding:
          insetPadding ??
          const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 280, maxWidth: 460),
        child: _glassLayer(
          context,
          borderRadius: radius,
          backgroundColor: backgroundColor,
          blurBackdrop: blurBackdrop,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (titleWidget != null) titleWidget,
              if (contentWidget != null) contentWidget,
              if (actionsWidget != null) actionsWidget,
            ],
          ),
        ),
      ),
    );
  }
}

/// Generic translucent frosted-glass Dialog wrapper for custom modal bodies.
class GlassDialog extends StatelessWidget {
  final Widget child;
  final EdgeInsets? insetPadding;
  final Color? backgroundColor;
  final ShapeBorder? shape;
  final bool blurBackdrop;

  const GlassDialog({
    super.key,
    required this.child,
    this.insetPadding,
    this.backgroundColor,
    this.shape,
    this.blurBackdrop = true,
  });

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(24);
    return Dialog(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shadowColor: Colors.transparent,
      insetPadding:
          insetPadding ??
          const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: _glassLayer(
        context,
        borderRadius: radius,
        backgroundColor: backgroundColor,
        blurBackdrop: blurBackdrop,
        child: child,
      ),
    );
  }
}
