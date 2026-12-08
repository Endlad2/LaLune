// SPDX-License-Identifier: Apache-2.0
//
// LaLune — точка входа Flutter-приложения.
//
// Архитектура:
//   Flutter UI ⟷ HTTP API (127.0.0.1:1062 или IP роутера) ⟷ платформенный бэкенд.
//
// Бэкенд запускается платформенным runner'ом:
//   * Linux   — main.cc запускает ~/.la-lune/LaLuneManager (через GUI sudo),
//               при закрытии окна шлёт POST /shutdown.
//   * Windows — main.cpp запускает %APPDATA%\.la-lune\LaLuneManager.exe
//               (манифест runas → UAC), WM_CLOSE → POST /shutdown.
//   * Android — MainActivity.onCreate → Backend(ctx).attachActivity(this).run(),
//               watchdog каждые 3 сек перезапускает Backend при смерти.
//   * iOS     — AppDelegate → Backend.shared.attach(window:).run(),
//               watchdog каждые 3 сек перезапускает Backend.
//
// OpenWRT:
//   Пользователь может подключиться к роутеру через
//   Настройки → Экспериментальное → Роутеры → «Подключить OpenWRT».
//   Тогда все API-запросы идут на IP роутера. Сверху показывается
//   зелёный баннер. При отключении — возврат на 127.0.0.1.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api/api_client.dart';
import 'backend_watchdog.dart';
import 'frame_metrics.dart';
import 'pages/connection_page.dart';
import 'pages/info_page.dart';
import 'pages/logs_page.dart';
import 'pages/settings_page.dart';
import 'state/configs_notifier.dart';
import 'state/update_provider.dart';
import 'state/vpn_notifier.dart';
import 'seasonal_effects.dart';
import 'theme/app_theme.dart';
import 'theme/assets.dart';
import 'theme/seasonal_theme.dart';
import 'widgets/navbar.dart';
import 'widgets/max_binding_actions.dart';
import 'widgets/router_banner.dart';
import 'widgets/update_dialog.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  startFrameMetrics();
  await ApiClient.initializeLocalPort();
  runApp(const ProviderScope(child: LaLuneApp()));
}

class _NoStretchScrollBehavior extends MaterialScrollBehavior {
  const _NoStretchScrollBehavior();

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    return child;
  }
}

class LaLuneApp extends StatefulWidget {
  const LaLuneApp({super.key});

  @override
  State<LaLuneApp> createState() => _LaLuneAppState();
}

class _LaLuneAppState extends State<LaLuneApp> {
  static const _preferenceKey = 'lalune.season';
  LaLuneSeason _season = LaLuneSeason.classic;
  ThemePack? _pack;
  bool _changing = true;
  SharedPreferences? _preferences;
  final _loaded = <LaLuneSeason, ThemePack>{};

  @override
  void initState() {
    super.initState();
    _restoreTheme();
  }

  Future<void> _restoreTheme() async {
    try {
      _preferences = await SharedPreferences.getInstance();
    } catch (error) {
      debugPrint('Theme preference unavailable: $error');
    }
    final saved = LaLuneSeason.byArchiveName(
      _preferences?.getString(_preferenceKey),
    );
    try {
      await _loadTheme(saved);
    } catch (error) {
      debugPrint('Could not load ${saved.archiveName} theme: $error');
      if (saved != LaLuneSeason.classic) {
        try {
          await _loadTheme(LaLuneSeason.classic);
        } catch (error) {
          debugPrint('Could not load the Default theme: $error');
        }
      }
    } finally {
      if (mounted) setState(() => _changing = false);
    }
  }

  Future<void> _loadTheme(LaLuneSeason season) async {
    final pack = _loaded[season] ??= await ThemePack.load(season);
    if (!mounted) return;
    setState(() {
      _season = season;
      _pack = pack;
    });
  }

  Future<bool> _selectTheme(LaLuneSeason season) async {
    if (_changing || (season == _season && _pack != null)) return true;
    setState(() => _changing = true);
    try {
      await _loadTheme(season);
      try {
        await _preferences?.setString(_preferenceKey, season.archiveName);
      } catch (error) {
        debugPrint('Could not save theme preference: $error');
      }
      return true;
    } catch (error) {
      debugPrint('Could not change the theme: $error');
      return false;
    } finally {
      if (mounted) setState(() => _changing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SeasonalTheme(
      season: _season,
      pack: _pack,
      changing: _changing,
      onSelect: _selectTheme,
      child: MaterialApp(
        title: 'LaLune',
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(season: _season),
        themeAnimationDuration: Duration.zero,
        scrollBehavior: const _NoStretchScrollBehavior(),
        home: const RootShell(),
      ),
    );
  }
}

class RootShell extends ConsumerStatefulWidget {
  const RootShell({super.key});

  @override
  ConsumerState<RootShell> createState() => _RootShellState();
}

class _RootShellState extends ConsumerState<RootShell> {
  static const _pageTransitionDuration = Duration(milliseconds: 280);

  int _currentPage = 0;
  late final PageController _pageController;

  @override
  void initState() {
    super.initState();
    _pageController = PageController();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(backendWatchdogProvider);
      _checkForUpdateOnStartup();
    });
  }

  Future<void> _checkForUpdateOnStartup() async {
    try {
      final result = await ref.read(updateCheckProvider.future);
      final update = result.update;
      if (mounted && update != null) await showReleaseUpdate(context, update);
    } catch (_) {
      // Offline startup is normal; Info shows errors for manual retries.
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  // ConfigsNotifier already refreshes the list after add/delete. Avoid
  // remounting the whole page, which caused visible flashes on Android.
  void _reloadConnection() {}

  void _onNavSelect(int i) {
    if (i == _currentPage || i < 0 || i >= 4) return;
    setState(() => _currentPage = i);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      // Sliding four backdrop-heavy pages at once is noticeably expensive on
      // mobile GPUs. Android gets an immediate tab switch; desktop keeps the
      // animated transition.
      _pageController.animateToPage(
        i,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    } else {
      _pageController.animateToPage(
        i,
        duration: _pageTransitionDuration,
        curve: Curves.easeInOutCubic,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final backendStatus = ref.watch(backendWatchdogProvider);
    ref.listen(maxBindingRequestsProvider, (previous, next) {
      maxBinding.open(context);
    });
    // Backend снова отвечает — догружаем список конфигов, если прошлая
    // загрузка не удалась (no-op, когда список уже загружен).
    ref.listen<BackendStatus>(backendWatchdogProvider, (prev, next) {
      if (next == BackendStatus.alive) {
        ref.read(configsProvider.notifier).reloadIfNeeded();
      }
    });

    final seasonal = SeasonalTheme.maybeOf(context);
    final season = seasonal?.season ?? LaLuneSeason.classic;
    final palette = SeasonPalette.of(season);
    final deviceWidth = MediaQuery.sizeOf(context).width;
    final wallpaper = seasonal?.pack?.artwork(
      Assets.background,
      cacheWidth: deviceWidth < 720 ? 960 : 1440,
    );
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: palette.background,
                image: wallpaper == null
                    ? null
                    : DecorationImage(
                        image: wallpaper,
                        fit: BoxFit.cover,
                        onError: (error, _) =>
                            debugPrint('Theme background: $error'),
                      ),
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      palette.accent.withOpacity(0.18),
                      Colors.transparent,
                      palette.secondary.withOpacity(0.14),
                    ],
                    stops: const [0, 0.52, 1],
                  ),
                ),
              ),
            ),
          ),
          SeasonalEffects(season: season.archiveName),
          BackdropGroup(
            child: SafeArea(
              child: Column(
                children: [
                  // Глобальный зелёный баннер, если подключены к OpenWRT-роутеру.
                  const RouterBanner(),
                  if (backendStatus == BackendStatus.dead)
                    _BackendOfflineBanner(),
                  Expanded(
                    child: RepaintBoundary(
                      child: PageView(
                        controller: _pageController,
                        physics: const PageScrollPhysics(
                          parent: ClampingScrollPhysics(),
                        ),
                        onPageChanged: (i) {
                          if (_currentPage != i) {
                            setState(() => _currentPage = i);
                          }
                        },
                        children: [
                          _RetainedPage(
                            key: const ValueKey('connection'),
                            child: ConnectionPage(onReload: _reloadConnection),
                          ),
                          const _RetainedPage(
                            key: ValueKey('settings'),
                            child: SettingsPage(),
                          ),
                          const _RetainedPage(
                            key: ValueKey('info'),
                            child: InfoPage(),
                          ),
                          const _RetainedPage(
                            key: ValueKey('logs'),
                            child: LogsPage(),
                          ),
                        ],
                      ),
                    ),
                  ),
                  NavBar(currentIndex: _currentPage, onSelect: _onNavSelect),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Keeps a visited page mounted so navigation preserves its scroll and form state.
class _RetainedPage extends StatefulWidget {
  const _RetainedPage({super.key, required this.child});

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

class _BackendOfflineBanner extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: const Color(0xFFB22A2A),
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 12),
      child: const Text(
        'Backend offline — перезапускаю...',
        textAlign: TextAlign.center,
        style: TextStyle(color: Colors.white, fontSize: 12),
      ),
    );
  }
}
