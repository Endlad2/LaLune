// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'navbar.dart';

/// The page viewport and backdrop stay out of tab indicator rebuilds.
class TabPager extends StatefulWidget {
  const TabPager({
    super.key,
    required this.pages,
    this.onPageChanged,
    this.onQrTap,
  });

  final List<Widget> pages;
  final ValueChanged<int>? onPageChanged;
  final VoidCallback? onQrTap;

  @override
  State<TabPager> createState() => _TabPagerState();
}

class _TabPagerState extends State<TabPager> {
  final _pageController = PageController();
  final _selected = ValueNotifier<int>(0);

  void _select(int target) {
    if (!_pageController.hasClients ||
        target < 0 ||
        target >= widget.pages.length) {
      return;
    }
    final page = _pageController.page ?? _selected.value.toDouble();
    if (page == target) return;

    final android =
        !kIsWeb && Theme.of(context).platform == TargetPlatform.android;
    if (MediaQuery.disableAnimationsOf(context) ||
        (android && (target - page).abs() > 1.01)) {
      // Don't build and rasterize every intermediate page for a distant tap.
      _pageController.jumpToPage(target);
      return;
    }
    _pageController.animateToPage(
      target,
      duration: Duration(milliseconds: android ? 220 : 280),
      curve: android ? Curves.easeOutCubic : Curves.easeInOutCubic,
    );
  }

  @override
  void dispose() {
    _pageController.dispose();
    _selected.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(
          child: RepaintBoundary(
            child: PageView(
              controller: _pageController,
              physics: const PageScrollPhysics(parent: ClampingScrollPhysics()),
              onPageChanged: (index) {
                _selected.value = index;
                widget.onPageChanged?.call(index);
              },
              children: [
                for (final (i, page) in widget.pages.indexed)
                  ValueListenableBuilder<int>(
                    valueListenable: _selected,
                    child: _RetainedPage(child: page),
                    builder:
                        (_, index, child) => TickerMode(
                          enabled: i != 0 || index == 0,
                          child: child!,
                        ),
                  ),
              ],
            ),
          ),
        ),
        ValueListenableBuilder<int>(
          valueListenable: _selected,
          builder: (_, index, _) => NavBar(
            currentIndex: index,
            onSelect: _select,
            onQrTap: widget.onQrTap,
          ),
        ),
      ],
    );
  }
}

/// Keep visited tabs mounted, preserving forms and scroll positions.
class _RetainedPage extends StatefulWidget {
  const _RetainedPage({required this.child});

  final Widget child;

  @override
  State<_RetainedPage> createState() => _RetainedPageState();
}

class _RetainedPageState extends State<_RetainedPage>
    with AutomaticKeepAliveClientMixin<_RetainedPage> {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
