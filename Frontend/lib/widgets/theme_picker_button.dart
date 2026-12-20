// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';

import '../theme/seasonal_theme.dart';
import '../theme/app_theme.dart';
import 'toast.dart';

/// Kept next to QR and Add in the connection toolbar on every platform.
class ThemePickerButton extends StatelessWidget {
  const ThemePickerButton({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = SeasonalTheme.maybeOf(context);
    if (theme == null) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final palette = SeasonPalette.of(theme.season);
    return SizedBox.square(
      dimension: 44,
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white.withValues(alpha: 0.07),
          border: Border.all(color: colors.primary.withValues(alpha: 0.48)),
        ),
        child: PopupMenuButton<LaLuneSeason>(
          tooltip: 'Тема: ${theme.season.label}',
          enabled: !theme.changing,
          initialValue: theme.season,
          position: PopupMenuPosition.under,
          offset: const Offset(0, 6),
          color: palette.surface.withValues(alpha: .96),
          surfaceTintColor: Colors.transparent,
          shadowColor: palette.background,
          elevation: 10,
          shape: RoundedRectangleBorder(
            side: BorderSide(color: palette.accent.withValues(alpha: .48)),
            borderRadius: BorderRadius.circular(20),
          ),
          padding: EdgeInsets.zero,
          iconSize: 21,
          icon:
              theme.changing
                  ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : Icon(theme.season.icon),
          itemBuilder:
              (menuContext) => [
                ...LaLuneSeason.values.map((season) {
                  return PopupMenuItem<LaLuneSeason>(
                    value: season,
                    child: Row(
                      children: [
                        Icon(season.icon, size: 20, color: palette.highlight),
                        const SizedBox(width: 10),
                        Text(season.label),
                        if (season == theme.season) ...[
                          const Spacer(),
                          const SizedBox(width: 12),
                          Icon(
                            Icons.check_rounded,
                            size: 18,
                            color: colors.primary,
                          ),
                        ],
                      ],
                    ),
                  );
                }),
                if (theme.season == LaLuneSeason.christmas)
                  PopupMenuItem<LaLuneSeason>(
                    enabled: true,
                    padding: EdgeInsets.zero,
                    child: Builder(
                      builder: (context) {
                        final current = SeasonalTheme.maybeOf(context) ?? theme;
                        return SwitchListTile(
                          title: const Text('Сугробы'),
                          activeTrackColor: palette.accent,
                          value: current.drifts,
                          onChanged: current.onDrifts,
                        );
                      },
                    ),
                  ),
              ],
          onSelected: (season) async {
            final changed = await theme.onSelect(season);
            if (!changed && context.mounted) {
              Toast.show(context, 'Не удалось загрузить тему');
            }
          },
        ),
      ),
    );
  }
}
