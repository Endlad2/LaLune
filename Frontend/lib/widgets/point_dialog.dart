// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';

/// Opens an app dialog with a short scale reveal. [origin] is relative to the
/// usable route surface; ordinary centered dialogs grow from their center.
Future<T?> showPointDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
  bool useRootNavigator = true,
  Alignment origin = Alignment.center,
  bool fade = true,
}) {
  final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
  final themes = InheritedTheme.capture(from: context, to: navigator.context);
  final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;

  return navigator.push<T>(
    RawDialogRoute<T>(
      pageBuilder: (context, _, __) =>
          SafeArea(child: themes.wrap(Builder(builder: builder))),
      barrierDismissible: barrierDismissible,
      barrierColor:
          barrierColor ??
          DialogTheme.of(context).barrierColor ??
          Theme.of(context).dialogTheme.barrierColor ??
          Colors.black54,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      transitionDuration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 220),
      transitionBuilder: (context, animation, _, child) {
        if (reduceMotion) return child;
        final eased = animation.drive(CurveTween(curve: Curves.easeOutCubic));
        final reveal = ScaleTransition(
          alignment: origin,
          scale: eased.drive(Tween<double>(begin: 0.06, end: 1)),
          child: child,
        );
        // Skip the temporary opacity layer on the lightweight route.
        return fade ? FadeTransition(opacity: eased, child: reveal) : reveal;
      },
      traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
    ),
  );
}
