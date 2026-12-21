// SPDX-License-Identifier: Apache-2.0
//
// Цветовые схемы сезонов; статусные цвета соединения остаются постоянными.
// Стеклянные поверхности используют палитру темы; способ отрисовки
// выбирает сам виджет.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'seasonal_theme.dart';

const Color kAccent = Color(0xFF2FBF71);
const Color kAccentRed = Color(0xFFE5484D);
const Color kAccentWhite = Color(0xFFF7FBF8);
const Color kAccentYellow = Color(0xFFE5484D);
const Color kAccentGreen = Color(0xFF73E6A6);
const Color kBackground = Color(0xFF07160F);
const Color kSurface = Color(0xFF0B2118);

// Дополнительные UI-токены для единой иерархии стекла и типографики.
const Color kGlassBorder = Color(0x24FFFFFF);
const Color kTextSecondary = Color(0xB8F7FBF8);
const Color kTextMuted = Color(0x7AF7FBF8);

class SeasonPalette {
  const SeasonPalette(
    this.accent,
    this.secondary,
    this.highlight,
    this.background,
    this.surface,
  );
  final Color accent, secondary, highlight, background, surface;

  static SeasonPalette of(LaLuneSeason season) => switch (season) {
    LaLuneSeason.classic => const SeasonPalette(
      Color(0xFF4A6CF7),
      Color(0xFF8F80EF),
      Color(0xFFB4C4FF),
      Color(0xFF0A0E2A),
      Color(0xFF0F1540),
    ),
    LaLuneSeason.halloween => const SeasonPalette(
      Color(0xFFFF7518),
      Color(0xFFB36AE2),
      Color(0xFFFFB347),
      Color(0xFF120D1C),
      Color(0xFF21142B),
    ),
    LaLuneSeason.christmas => const SeasonPalette(
      kAccent,
      kAccentRed,
      kAccentGreen,
      kBackground,
      kSurface,
    ),
  };

  static SeasonPalette fromContext(BuildContext context) =>
      of(SeasonalTheme.maybeOf(context)?.season ?? LaLuneSeason.classic);
}

/// A low-opacity tint over the wallpaper, with brighter edges than the
/// centre. Kept separate from blur so Android cards can scroll without
/// allocating a filter for each card.
BoxDecoration glassSurfaceDecoration({
  required SeasonPalette palette,
  required BorderRadius radius,
  required bool isNavigation,
  double depth = 0.07,
}) {
  final boost = depth.clamp(0.0, 0.30) * 0.3;
  final tint = Color.alphaBlend(
    palette.highlight.withValues(alpha: 0.16),
    palette.surface,
  );
  return BoxDecoration(
    borderRadius: radius,
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      stops: const [0, 0.45, 0.76, 1],
      colors: [
        tint.withValues(alpha: (isNavigation ? 0.42 : 0.35) + boost),
        palette.surface.withValues(alpha: (isNavigation ? 0.24 : 0.22) + boost),
        palette.background.withValues(
          alpha: (isNavigation ? 0.29 : 0.19) + boost,
        ),
        tint.withValues(alpha: (isNavigation ? 0.34 : 0.29) + boost),
      ],
    ),
    border: Border.all(color: const Color(0x66FFFFFF), width: 0.8),
  );
}

ThemeData buildAppTheme({LaLuneSeason season = LaLuneSeason.classic}) {
  final palette = SeasonPalette.of(season);
  final base = ThemeData.dark(useMaterial3: true);
  final baseText = base.textTheme.apply(
    fontFamily: 'Nunito',
    bodyColor: kAccentWhite,
    displayColor: kAccentWhite,
  );

  return base.copyWith(
    scaffoldBackgroundColor: Colors.transparent,
    // Avoid first-interaction shader work for a decorative ink effect.
    splashFactory: !kIsWeb && base.platform == TargetPlatform.android
        ? InkRipple.splashFactory
        : InkSparkle.splashFactory,
    colorScheme: base.colorScheme.copyWith(
      primary: palette.accent,
      onPrimary: Colors.white,
      secondary: palette.secondary,
      onSecondary: Colors.white,
      surface: palette.surface.withOpacity(0.36),
      onSurface: kAccentWhite,
      outline: kGlassBorder,
      error: kAccentRed,
    ),
    textTheme: baseText.copyWith(
      titleLarge: baseText.titleLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.2,
        height: 1.25,
      ),
      titleMedium: baseText.titleMedium?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.1,
        height: 1.3,
      ),
      bodyMedium: baseText.bodyMedium?.copyWith(height: 1.4),
      bodySmall: baseText.bodySmall?.copyWith(
        color: kTextSecondary,
        height: 1.35,
      ),
      labelLarge: baseText.labelLarge?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: 0.2,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white.withOpacity(0.06),
      hoverColor: Colors.white.withOpacity(0.09),
      hintStyle: const TextStyle(color: kTextMuted),
      labelStyle: const TextStyle(color: kTextSecondary),
      floatingLabelStyle: TextStyle(
        color: palette.highlight,
        fontWeight: FontWeight.w600,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: Colors.white.withOpacity(0.14)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: Colors.white.withOpacity(0.14)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: palette.accent, width: 1.5),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: kAccentRed.withOpacity(0.8)),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: kAccentRed, width: 1.5),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        disabledBackgroundColor: Colors.transparent,
        disabledForegroundColor: const Color(0x99FFFFFF),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ).copyWith(backgroundBuilder: _glassButton(palette)),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style:
          ElevatedButton.styleFrom(
            backgroundColor: Colors.transparent,
            foregroundColor: Colors.white,
            disabledBackgroundColor: Colors.transparent,
            disabledForegroundColor: Colors.white.withOpacity(0.55),
            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            textStyle: const TextStyle(
              fontFamily: 'Nunito',
              fontWeight: FontWeight.w700,
              letterSpacing: 0.2,
            ),
            elevation: 0,
          ).copyWith(
            backgroundBuilder: _glassButton(palette),
            overlayColor: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.pressed)) {
                return Colors.white.withOpacity(0.16);
              }
              if (states.contains(WidgetState.hovered)) {
                return Colors.white.withOpacity(0.10);
              }
              return null;
            }),
          ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: kAccentWhite,
        side: BorderSide(color: Colors.white.withOpacity(0.18)),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        textStyle: const TextStyle(
          fontFamily: 'Nunito',
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: kTextSecondary,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: kAccentWhite,
        hoverColor: Colors.white.withOpacity(0.08),
        highlightColor: Colors.white.withOpacity(0.12),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? kAccentWhite
            : Colors.white.withOpacity(0.78),
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? palette.accent.withOpacity(0.78)
            : Colors.white.withOpacity(0.10),
      ),
      trackOutlineColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? Colors.transparent
            : Colors.white.withOpacity(0.18),
      ),
    ),
    dividerTheme: DividerThemeData(
      color: Colors.white.withOpacity(0.09),
      thickness: 1,
      space: 1,
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: palette.surface.withOpacity(0.94),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.white.withOpacity(0.14)),
      ),
      textStyle: const TextStyle(
        fontFamily: 'Nunito',
        fontSize: 12,
        color: kAccentWhite,
      ),
    ),
    dialogTheme: const DialogThemeData(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(16)),
      ),
    ),
  );
}

/// Reuses the surface already blurred by the active modal/card instead of
/// allocating another backdrop filter for every button in a scrolling list.
ButtonLayerBuilder _glassButton(SeasonPalette palette) {
  return (context, states, child) {
    final disabled = states.contains(WidgetState.disabled);
    final accent = palette.accent;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: Colors.white.withOpacity(disabled ? 0.12 : 0.27),
        ),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.alphaBlend(
              const Color(0x33FFFFFF),
              accent,
            ).withOpacity(disabled ? 0.12 : 0.42),
            accent.withOpacity(disabled ? 0.07 : 0.22),
          ],
        ),
      ),
      child: child,
    );
  };
}
