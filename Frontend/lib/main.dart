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
//   * iOS     — AppDelegate → Backend.shared.run(); возврат в приложение
//               восстанавливает HTTP-слушатель, не сбрасывая VPN.
//
// OpenWRT:
//   Пользователь может подключиться к роутеру через
//   Настройки → Экспериментальное → Роутеры → «Подключить OpenWRT».
//   Тогда все API-запросы идут на IP роутера. Сверху показывается
//   зелёный баннер. При отключении — возврат на 127.0.0.1.

import 'dart:async';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'api/api_client.dart';
import 'backend_watchdog.dart';
import 'frame_metrics.dart';
import 'pages/connection_page.dart';
import 'pages/info_page.dart';
import 'pages/logs_page.dart';
import 'pages/settings_page.dart';
import 'state/configs_notifier.dart';
import 'state/providers.dart';
import 'state/update_provider.dart';
import 'state/vk_notifier.dart';
import 'state/vpn_notifier.dart';
import 'seasonal_effects.dart';
import 'theme/effect_budget.dart';
import 'theme/app_theme.dart';
import 'theme/assets.dart';
import 'theme/seasonal_theme.dart';
import 'utils/config_input.dart';
import 'widgets/binding_import_export.dart';
import 'widgets/qr_scanner_dialog.dart';
import 'widgets/toast.dart';
import 'widgets/tab_pager.dart';
import 'widgets/max_binding_actions.dart';
import 'widgets/router_banner.dart';
import 'widgets/update_dialog.dart';

const _configLinkChannel = MethodChannel('com.lalune/config-links');
const _bindingEventsChannel = MethodChannel('com.lalune/binding-events');
final _startupConfigLinks = <String>[];

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  await _configureAndroidSystemBars();
  _startupConfigLinks.addAll(
    arguments.where(
      (argument) => argument.toLowerCase().startsWith('lalune://'),
    ),
  );
  startFrameMetrics();
  await ApiClient.initializeLocalPort();
  runApp(const ProviderScope(child: LaLuneApp()));
}

/// Android 15+ forces edge-to-edge windows. Without an explicit dark system
/// navigation bar the three-button navigation icons can end up white on the
/// light window background and become almost invisible (reported on Android 17).
Future<void> _configureAndroidSystemBars() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  try {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        systemNavigationBarColor: Color(0xFF050812),
        systemNavigationBarIconBrightness: Brightness.light,
        systemNavigationBarDividerColor: Color(0xFF050812),
      ),
    );
  } catch (error) {
    debugPrint('Android system bars: $error');
  }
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
  bool _drifts = true;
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
    _drifts = _preferences?.getBool("lalune.drifts") ?? true;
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
      drifts: _drifts,
      onDrifts: (value) async {
        setState(() => _drifts = value);
        try {
          await _preferences?.setBool('lalune.drifts', value);
        } catch (error) {
          debugPrint('Snow preference: $error');
        }
      },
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
  final _home = ValueNotifier(true);
  final _pendingLinks = <String>[];
  final _linkHttpClient = http.Client();
  late final _localLinkApi = ApiClient(httpClient: _linkHttpClient);
  bool _importing = false;

  @override
  void initState() {
    super.initState();
    _configLinkChannel.setMethodCallHandler((call) async {
      final value = call.arguments;
      if (call.method == 'open' && value is String) _queueLink(value);
    });
    _bindingEventsChannel.setMethodCallHandler((call) async {
      if (call.method == 'event' && call.arguments is Map) {
        unawaited(
          _handleBindingEvent(Map<String, dynamic>.from(call.arguments as Map)),
        );
      }
    });
    unawaited(_announceBindingEventsReady());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(backendWatchdogProvider);
      for (final link in _startupConfigLinks) {
        _queueLink(link);
      }
      _startupConfigLinks.clear();
      unawaited(_readInitialLink());
      _checkForUpdateOnStartup();
    });
  }

  Future<void> _announceBindingEventsReady() async {
    try {
      await _bindingEventsChannel.invokeMethod<void>('ready');
    } on MissingPluginException {
      // Other platforms only import bindings through the settings UI.
    } on PlatformException {
      // The native side will queue events and retry on the next app start.
    }
  }

  Future<void> _handleBindingEvent(Map<String, dynamic> event) async {
    final type = event['type'];
    if (type == 'error') {
      final message =
          (event['message'] ??
                  event['error'] ??
                  'Не удалось импортировать привязки')
              .toString();
      if (mounted) Toast.show(context, message, isError: true);
      return;
    }
    if (type != 'import') return;
    ref.read(vkProvider.notifier).refresh();
    await maxBinding.reload();
    if (!mounted) return;
    Toast.show(
      context,
      bindingSuccessMessage(event['bound']),
      isError: event['ok'] != true,
    );
  }

  Future<void> _readInitialLink() async {
    try {
      final link = await _configLinkChannel.invokeMethod<String>('takeInitial');
      if (mounted && link != null) _queueLink(link);
    } on MissingPluginException {
      // Desktop runners can provide the URI as a command-line argument.
    } on PlatformException {
      if (mounted) {
        Toast.show(
          context,
          'Не удалось прочитать ссылку импорта',
          isError: true,
        );
      }
    }
  }

  void _queueLink(String value) {
    if (_pendingLinks.contains(value)) return;
    if (_pendingLinks.length >= 16) return;
    _pendingLinks.add(value);
    unawaited(_importLinks());
  }

  Future<void> _importLinks() async {
    if (_importing) return;
    _importing = true;
    try {
      while (mounted && _pendingLinks.isNotEmpty) {
        final link = _pendingLinks.removeAt(0);
        final detected = detectConfigInput(link);
        if (!link.toLowerCase().startsWith('lalune://') ||
            detected == null ||
            detected.isSubscription) {
          Toast.show(context, 'Некорректная ссылка LaLune', isError: true);
          continue;
        }
        var ready = false;
        for (var attempt = 0; mounted && attempt < 12; attempt++) {
          if (await _localLinkApi.ping()) {
            ready = true;
            break;
          }
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        if (!mounted) return;
        var ok = false;
        if (ready) {
          try {
            final configs = await _localLinkApi.getJsonList('/configs');
            final stored = configs.any(
              (item) =>
                  item is Map &&
                  item['rawLink'] == detected.payload &&
                  item['protocol'] == detected.protocol,
            );
            if (!stored) {
              await _localLinkApi.postJson('/configs', {
                'link': detected.payload,
                'protocol': detected.protocol,
              });
            }
            ok = true;
            if (mounted && ref.read(apiClientProvider).isLocalhost) {
              await ref.read(configsProvider.notifier).reload();
            }
          } catch (_) {
            // The profile is never sent to an active router on an import link.
          }
        }
        if (!mounted) return;
        Toast.show(
          context,
          ok ? 'Конфиг импортирован' : 'Не удалось импортировать конфиг',
          isError: !ok,
        );
      }
    } finally {
      _importing = false;
    }
  }

  @override
  void dispose() {
    _configLinkChannel.setMethodCallHandler(null);
    _bindingEventsChannel.setMethodCallHandler(null);
    _home.dispose();
    _linkHttpClient.close();
    super.dispose();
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
        unawaited(_importLinks());
      }
    });

    final seasonal = SeasonalTheme.maybeOf(context);
    final season = seasonal?.season ?? LaLuneSeason.classic;
    final palette = SeasonPalette.of(season);
    final deviceWidth = MediaQuery.sizeOf(context).width;
    final wallpaper = seasonal?.pack?.artwork(
      Assets.background,
      cacheWidth: compactEffects ? 540 : (deviceWidth < 720 ? 960 : 1440),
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
          ValueListenableBuilder<bool>(
            valueListenable: _home,
            builder: (_, home, child) {
              // The interactive layer already supplies falling snow here.
              if (compactEffects &&
                  home &&
                  season == LaLuneSeason.christmas &&
                  seasonal!.drifts)
                return const SizedBox.expand();
              return child!;
            },
            child: SeasonalEffects(season: season.archiveName),
          ),
          BackdropGroup(
            child: SafeArea(
              child: Column(
                children: [
                  // Глобальный зелёный баннер, если подключены к OpenWRT-роутеру.
                  const RouterBanner(),
                  if (backendStatus == BackendStatus.dead)
                    _BackendOfflineBanner(),
                  Expanded(
                    child: TabPager(
                      onPageChanged: (page) => _home.value = page == 0,
                      pages: [
                        ConnectionPage(onReload: _reloadConnection),
                        const SettingsPage(),
                        const InfoPage(),
                        const LogsPage(),
                      ],
                      onQrTap:
                          supportsQrScanner &&
                              defaultTargetPlatform == TargetPlatform.android
                          ? _onQrTap
                          : null,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _onQrTap() async {
    final value = await showQrScannerDialog(
      context,
      description: 'Отсканируйте QR-код с привязками или ссылкой lalune://.',
    );
    if (!mounted || value == null || value.isEmpty) return;
    final binding = decodeBindingQr(value);
    if (binding != null) {
      await applyBindingFile(binding, ref, context);
    } else if (value.toLowerCase().startsWith('lalune://')) {
      _queueLink(value);
    } else {
      Toast.show(context, 'Неизвестный формат QR-кода', isError: true);
    }
  }
}

void _reloadConnection() {
  // ConfigsNotifier already refreshes after edits without remounting the page.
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
