// SPDX-License-Identifier: Apache-2.0

import 'dart:ui';

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/assets.dart';
import '../theme/seasonal_theme.dart';
import 'android_frost.dart';

class NavBar extends StatelessWidget {
  final int currentIndex;
  final ValueChanged<int> onSelect;
  final VoidCallback? onQrTap;

  const NavBar({
    super.key,
    required this.currentIndex,
    required this.onSelect,
    this.onQrTap,
  });

  static const _items = [
    _NavItem(icon: Assets.connect, label: 'Подключение'),
    _NavItem(icon: Assets.settings, label: 'Настройки'),
    _NavItem(icon: Assets.info, label: 'Информация'),
    _NavItem(icon: Assets.logs, label: 'Логи'),
  ];

  @override
  Widget build(BuildContext context) {
    final palette = SeasonPalette.fromContext(context);
    final borderRadius = BorderRadius.circular(20);
    final android = usesAndroidFrost(context);
    final bar = DecoratedBox(
      decoration: glassSurfaceDecoration(
        palette: palette,
        radius: borderRadius,
        isNavigation: true,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          children: [
            for (var i = 0; i < _items.length; i++)
              Expanded(
                child: _NavButton(
                  item: _items[i],
                  selected: i == currentIndex,
                  onTap: () => onSelect(i),
                ),
              ),
            if (onQrTap case final onTap?) ...[
              const SizedBox(width: 6),
              Expanded(child: _QrNavButton(onTap: onTap)),
            ],
          ],
        ),
      ),
    );

    final Widget surface;
    if (android) {
      surface = AndroidFrost(child: bar);
    } else {
      final filter = ImageFilter.blur(
        sigmaX: 16,
        sigmaY: 16,
        tileMode: TileMode.clamp,
      );
      surface =
          BackdropGroup.of(context) == null
              ? BackdropFilter(filter: filter, child: bar)
              : BackdropFilter.grouped(filter: filter, child: bar);
    }
    final content = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.16),
            blurRadius: 14,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(borderRadius: borderRadius, child: surface),
    );

    return SafeArea(
      top: false,
      child: RepaintBoundary(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
          child: content,
        ),
      ),
    );
  }
}

class _NavItem {
  final String icon;
  final String label;
  const _NavItem({required this.icon, required this.label});
}

class _QrNavButton extends StatefulWidget {
  final VoidCallback onTap;
  const _QrNavButton({required this.onTap});

  @override
  State<_QrNavButton> createState() => _QrNavButtonState();
}

class _QrNavButtonState extends State<_QrNavButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final scale = _pressed ? 0.90 : (_hover ? 0.96 : 1.0);
    final chipColor =
        _hover ? Colors.white.withOpacity(0.09) : Colors.transparent;
    final chipBorder =
        _hover ? Colors.white.withOpacity(0.20) : Colors.transparent;
    final labelColor = Colors.white.withOpacity(_hover ? 0.94 : 0.60);
    final iconOpacity = _hover ? 0.98 : 0.80;

    return Semantics(
      button: true,
      label: 'QR импорт',
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit:
            (_) => setState(() {
              _hover = false;
              _pressed = false;
            }),
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedScale(
                  scale: scale,
                  duration: const Duration(milliseconds: 140),
                  curve: Curves.easeOutCubic,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOut,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: chipColor,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: chipBorder, width: 1),
                    ),
                    child: SizedBox(
                      width: 28,
                      height: 28,
                      child: Center(
                        child: AnimatedOpacity(
                          opacity: iconOpacity,
                          duration: const Duration(milliseconds: 180),
                          child: const Icon(
                            Icons.qr_code_scanner_rounded,
                            size: 22,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 3),
                AnimatedDefaultTextStyle(
                  duration: const Duration(milliseconds: 200),
                  style: TextStyle(
                    fontFamily: 'Nunito',
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: labelColor,
                  ),
                  child: const Text(
                    'QR',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 2),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NavButton extends StatefulWidget {
  final _NavItem item;
  final bool selected;
  final VoidCallback onTap;

  const _NavButton({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_NavButton> createState() => _NavButtonState();
}

class _NavButtonState extends State<_NavButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final active = widget.selected;
    final scale = _pressed ? 0.90 : (_hover ? 0.96 : 1.0);
    final activeColor = SeasonPalette.fromContext(context).highlight;

    final chipColor =
        active
            ? activeColor.withOpacity(0.16)
            : (_hover ? Colors.white.withOpacity(0.09) : Colors.transparent);

    final chipBorder =
        active
            ? activeColor.withOpacity(0.32)
            : (_hover ? Colors.white.withOpacity(0.20) : Colors.transparent);

    final labelColor =
        active ? activeColor : Colors.white.withOpacity(_hover ? 0.94 : 0.60);

    final iconOpacity = active ? 1.0 : (_hover ? 0.98 : 0.80);
    final iconSize = widget.item.icon == Assets.info ? 28.0 : 25.0;

    return Semantics(
      button: true,
      selected: active,
      label: widget.item.label,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit:
            (_) => setState(() {
              _hover = false;
              _pressed = false;
            }),
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedScale(
                  scale: scale,
                  duration: const Duration(milliseconds: 140),
                  curve: Curves.easeOutCubic,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOut,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: chipColor,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: chipBorder, width: 1),
                    ),
                    child: SizedBox(
                      width: 28,
                      height: 28,
                      child: Center(
                        child: AnimatedOpacity(
                          opacity: iconOpacity,
                          duration: const Duration(milliseconds: 180),
                          child: ThemedImage(
                            widget.item.icon,
                            width: iconSize,
                            height: iconSize,
                            cacheWidth: 96,
                            fit: BoxFit.contain,
                            filterQuality: FilterQuality.medium,
                            errorBuilder:
                                (_, __, ___) => Icon(
                                  Icons.circle_outlined,
                                  size: 24,
                                  color:
                                      active
                                          ? activeColor
                                          : Colors.white.withOpacity(0.7),
                                ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 3),
                AnimatedDefaultTextStyle(
                  duration: const Duration(milliseconds: 200),
                  style: TextStyle(
                    fontFamily: 'Nunito',
                    fontSize: 10.5,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                    color: labelColor,
                  ),
                  child: Text(
                    widget.item.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 2),
                AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOut,
                  width: active ? 16 : 0,
                  height: 2.5,
                  decoration: BoxDecoration(
                    color: activeColor,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
