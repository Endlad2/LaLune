// SPDX-License-Identifier: Apache-2.0

import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import 'android_frost.dart';

double _dialogBlurSigma() {
  if (kIsWeb) return 14.0;
  return defaultTargetPlatform == TargetPlatform.android ? 16.0 : 18.0;
}

BoxDecoration _dialogGlassDecoration(
  BorderRadius borderRadius,
  Color? requested,
  SeasonPalette palette, {
  required bool blurBackdrop,
  required bool android,
}) {
  final baseTop =
      android
          ? Color.alphaBlend(
            const Color(0x10FFFFFF),
            palette.surface,
          ).withOpacity(0.76)
          : !blurBackdrop
          ? Color.alphaBlend(const Color(0x10FFFFFF), palette.surface)
          : requested != null
          ? requested.withOpacity(0.54)
          : palette.surface.withOpacity(0.56);
  final baseBottom =
      android
          ? palette.background.withOpacity(0.70)
          : !blurBackdrop
          ? palette.background
          : requested != null
          ? requested.withOpacity(0.46)
          : palette.background.withOpacity(0.48);

  return BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [baseTop, baseBottom],
    ),
    borderRadius: borderRadius,
    border: Border.all(color: Colors.white.withOpacity(0.18), width: 1),
    boxShadow:
        blurBackdrop && !android
            ? [
              BoxShadow(
                color: Colors.black.withOpacity(0.38),
                blurRadius: 28,
                offset: const Offset(0, 12),
              ),
            ]
            : null,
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
  if (android) {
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
    final radius = BorderRadius.circular(18);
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

  const GlassDialog({
    super.key,
    required this.child,
    this.insetPadding,
    this.backgroundColor,
    this.shape,
  });

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(18);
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
        child: child,
      ),
    );
  }
}
