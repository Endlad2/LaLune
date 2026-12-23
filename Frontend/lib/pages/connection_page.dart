// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../widgets/glass_dialog.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:flutter/services.dart';

import '../api/api_exception.dart';
import '../models/config_item.dart';
import '../models/vpn_status.dart';
import '../models/subscription.dart';
import '../state/configs_notifier.dart';
import '../state/logs_notifier.dart';
import '../state/providers.dart';
import '../state/subscriptions_notifier.dart';
import '../state/vpn_notifier.dart';
import '../utils/config_input.dart';
import '../utils/open_url.dart';
import '../utils/profile_ping.dart';
import '../utils/vpn_label.dart';
import '../widgets/config_selector.dart';
import '../widgets/moon_button.dart';
import '../widgets/snow_drifts.dart';
import '../widgets/qr_scanner_dialog.dart';
import '../widgets/toast.dart';
import '../widgets/theme_picker_button.dart';
import 'add_config_dialog.dart';
import '../widgets/point_dialog.dart';

String _formatTrafficBytes(int value) {
  if (value < 1024) return '$value B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var amount = value / 1024.0;
  var unit = 0;
  while (amount >= 1024 && unit < units.length - 1) {
    amount /= 1024;
    unit++;
  }
  return '${amount.toStringAsFixed(amount >= 100 ? 0 : 1)} ${units[unit]}';
}

String _formatTrafficRate(int bytesPerSecond) =>
    '${_formatTrafficBytes(bytesPerSecond)}/s';

class ConnectionPage extends ConsumerStatefulWidget {
  final VoidCallback? onReload;
  const ConnectionPage({super.key, this.onReload});

  @override
  ConsumerState<ConnectionPage> createState() => _ConnectionPageState();
}

class _ConnectionPageState extends ConsumerState<ConnectionPage> {
  final _snow = SnowSurfaces();
  final Map<String, int> _profilePings = <String, int>{};
  Set<String> _attemptedPings = {};
  bool _measuringPings = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(() => ref.read(configsProvider.notifier).reload());
  }

  Future<void> _toggle() async {
    if (_measuringPings) return;
    final vpn = ref.read(vpnProvider);
    if (vpn.state == 'disconnecting') return;
    if (vpn.connected ||
        vpn.state == 'connecting' ||
        vpn.state == 'checking') {
      // The backend counters reset on the next connection. Take a bounded
      // final sample before disconnecting so the last polling interval is not
      // routinely lost; a slow/unavailable backend must not block shutdown.
      try {
        await ref.read(subscriptionsProvider.notifier)
            .flushTraffic().timeout(const Duration(seconds: 1));
      } catch (_) {}
      if (!mounted) return;
      final ok = await ref.read(vpnProvider.notifier).disconnect();
      if (!mounted) return;
      Toast.show(
        context,
        ok ? 'Отключено' : 'Не удалось отключиться',
        isError: !ok,
      );
      return;
    }
    final cfgState = ref.read(configsProvider);
    final sel = cfgState.selected;
    if (sel == null) {
      Toast.show(
        context,
        cfgState.loaded
            ? 'Выберите конфиг'
            : 'Список конфигов ещё не загружен — backend недоступен',
        isError: true,
      );
      return;
    }
    // Просроченный конфиг подписки подключать нельзя.
    final owner = ref.read(subscriptionsProvider).ownerOf(sel.id);
    if (owner != null) {
      for (final c in owner.configs) {
        if (owner.backendIds[c.key] == sel.id && c.expired) {
          Toast.show(context, 'Срок действия конфига «${c.name}» истёк',
              isError: true);
          return;
        }
      }
    }
    if (sel.protocol.toLowerCase() == 'jorey' &&
        (defaultTargetPlatform == TargetPlatform.iOS || kIsWeb)) {
      Toast.show(context, 'Для подключения используйте клиент Jorey.', isError: true);
      return;
    }
    // Новое подключение — новый лог: стираем старые записи в момент нажатия.
    await ref.read(logsProvider.notifier).clear();
    if (!mounted) return;
    // Keep the tracker hand-off next to the synchronous transition to
    // connecting; otherwise a timer can observe the old disconnected state.
    ref.read(subscriptionsProvider.notifier).beginConnection(owner?.id, configId: sel.id);
    final ok = await ref.read(vpnProvider.notifier).connect(sel.id);
    if (!mounted) return;
    if (ok) {
      Toast.show(context, 'Подключение...');
    } else {
      final message = ref.read(vpnProvider).message;
      Toast.show(
        context,
        message.isNotEmpty && message != 'Ошибка подключения'
            ? message
            : 'Ошибка подключения',
        isError: true,
      );
    }
  }

  Future<void> _measureAllPings() async {
    if (_measuringPings) return;
    final configs = ref.read(configsProvider);
    final subs = ref.read(subscriptionsProvider);
    final managedIds = subs.managedIds;
    final profiles = [
      for (final config in configs.items)
        if (!managedIds.contains(config.id))
          PingProfile(configPingKey(config.id), config.id),
      for (final sub in subs.items)
        for (final config in sub.configs)
          PingProfile(subConfigPingKey(sub.id, config), sub.backendIds[config.key],
              link: config.expired ? null : config.config,
              protocol: config.protocol),
    ];
    final api = ref.read(apiClientProvider);
    final backend = api.baseUrl;
    var backendChanged = false;
    final backendChanges = api.baseUrlChanges.listen((_) {
      backendChanged = true;
    });
    bool onSameBackend() => !backendChanged && api.baseUrl == backend;
    var stop = false;
    String? error;
    setState(() {
      _measuringPings = true;
      _attemptedPings = {};
      _profilePings.clear();
    });
    try {
      final initial = VpnStatus.fromJson(await api.getJson('/vpn/status'));
      if (!initial.connected && initial.state != 'disconnected' && initial.state != 'error') {
        throw ApiException('Дождитесь завершения операции VPN');
      }
      // Expired subscription profiles cannot be newly connected. They can
      // still be measured if one was already active when the request began.
      final eligible = initial.connected
          ? profiles
          : profiles.where((profile) => profile.link != null ||
              profile.key.startsWith('config:'));
      final result = await measurePings(
        profiles: eligible,
        connected: initial.connected,
        activeId: initial.configId,
        canContinue: () => mounted && onSameBackend() && !stop,
        measure: (body) async {
          try {
            final response = await api.postJson('/vpn/measure', body,
                timeout: initial.connected
                    ? const Duration(seconds: 15)
                    : const Duration(minutes: 4));
            final latency = response['latencyMs'];
            return latency is num && latency.isFinite && latency > 0
                ? latency.toInt()
                : null;
          } on ApiException catch (e) {
            if (e.statusCode == null || e.statusCode == 403 ||
                e.statusCode == 409 || e.statusCode == 501 ||
                e.statusCode == 405) {
              stop = true;
            }
            if (stop || initial.connected) error = e.message;
            return null;
          }
        },
      );
      if (!mounted || !onSameBackend()) return;
      setState(() {
        _attemptedPings = result.attempted;
        _profilePings.addAll(result.latencies);
      });
      Toast.show(context, error ?? (result.attempted.isEmpty
          ? 'Нет профилей для проверки'
          : 'Задержка измерена: ${result.latencies.length} из ${result.attempted.length}'),
          isError: error != null || (result.attempted.isNotEmpty && result.latencies.isEmpty));
    } catch (e) {
      if (mounted && onSameBackend()) {
        Toast.show(context, e is ApiException ? e.message : 'Ошибка замера задержки', isError: true);
      }
    } finally {
      await backendChanges.cancel();
      if (mounted) setState(() => _measuringPings = false);
    }
  }

  Future<void> _showAddDialog() async {
    final result = await showAddConfigDialog(context);
    if (result == null) return;
    if (result.link.isEmpty) {
      if (!mounted) return;
      Toast.show(context, 'Введите ссылку', isError: true);
      return;
    }
    // Подписка LaLuneSUB: http(s)-ссылка или data:-URL с JSON.
    if (result.protocol == 'LaLuneSUB' || looksLikeSubscription(result.link)) {
      final error =
          await ref.read(subscriptionsProvider.notifier).add(result.link);
      if (!mounted) return;
      if (error == null) {
        Toast.show(context, 'Подписка добавлена');
      } else {
        Toast.show(context, error,
            isError: true, duration: const Duration(seconds: 6));
      }
      return;
    }
    final ok = await ref
        .read(configsProvider.notifier)
        .add(result.link, result.protocol);
    if (!mounted) return;
    if (ok) {
      Toast.show(context, 'Профиль сохранён');
      widget.onReload?.call();
    } else {
      final error = ref.read(configsProvider).error;
      Toast.show(
        context,
        error == null || error.trim().isEmpty
            ? 'Не удалось сохранить профиль'
            : 'Не удалось сохранить: $error',
        isError: true,
        duration: const Duration(seconds: 7),
      );
    }
  }

  Future<void> _showQrScanner() async {
    final raw = await showQrScannerDialog(context);
    if (raw == null || !mounted) return;

    final detected = detectConfigInput(raw);
    if (detected == null) {
      Toast.show(
        context,
        'QR не похож на CSQTT, CSQTTR, ToTS, WDTToR, MRTT, Soar или ссылку подписки',
        isError: true,
        duration: const Duration(seconds: 5),
      );
      return;
    }

    if (detected.isSubscription) {
      final error =
          await ref.read(subscriptionsProvider.notifier).add(detected.payload);
      if (!mounted) return;
      Toast.show(
        context,
        error == null ? 'Подписка добавлена из QR' : error,
        isError: error != null,
        duration: error == null
            ? const Duration(seconds: 3)
            : const Duration(seconds: 6),
      );
      return;
    }

    final ok = await ref
        .read(configsProvider.notifier)
        .add(detected.payload, detected.protocol);
    if (!mounted) return;
    if (ok) {
      Toast.show(context, 'Профиль ${detected.protocol} добавлен из QR');
      widget.onReload?.call();
    } else {
      final error = ref.read(configsProvider).error;
      Toast.show(
        context,
        error == null || error.trim().isEmpty
            ? 'Не удалось добавить профиль из QR'
            : 'Не удалось добавить: $error',
        isError: true,
        duration: const Duration(seconds: 7),
      );
    }
  }

  Future<void> _confirmDelete(int id) async {
    final ok = await showPointDialog<bool>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (ctx) => GlassAlertDialog(
          shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: Colors.white.withOpacity(0.1)),
        ),
        title: const Text('Удалить конфиг?'),
        content: const Text('Это действие нельзя отменить.',
            style: TextStyle(color: Colors.white70)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Отмена'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final deleted = await ref.read(configsProvider.notifier).delete(id);
      if (!mounted) return;
      if (!deleted) {
        final error = ref.read(configsProvider).error;
        Toast.show(
          context,
          error == null || error.trim().isEmpty
              ? 'Не удалось удалить профиль'
              : 'Не удалось удалить: $error',
          isError: true,
          duration: const Duration(seconds: 7),
        );
        return;
      }
      widget.onReload?.call();
    }
  }

  // ---------------------------------------------------------------- подписки

  Future<void> _refreshSubscriptions() async {
    await ref.read(subscriptionsProvider.notifier).refreshAll();
    if (!mounted) return;
    final failed = ref
        .read(subscriptionsProvider)
        .items
        .where((s) => s.error != null)
        .length;
    Toast.show(
      context,
      failed == 0 ? 'Подписки обновлены' : 'Не удалось обновить подписок: $failed',
      isError: failed > 0,
    );
  }

  Future<void> _openSubControl(Subscription sub) async {
    final url = sub.subControl;
    if (url == null) return;
    final ok = await openExternalUrl(ref.read(apiClientProvider), url);
    if (ok || !mounted) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) Toast.show(context, 'Ссылка скопирована: $url');
  }

  Future<void> _selectSubConfig(Subscription sub, SubConfig config) async {
    if (config.expired) {
      Toast.show(context, 'Срок действия конфига «${config.name}» истёк',
          isError: true);
      return;
    }
    final id =
        await ref.read(subscriptionsProvider.notifier).materialize(sub, config);
    if (!mounted) return;
    if (id == null) {
      Toast.show(context, 'Не удалось подготовить конфиг «${config.name}»',
          isError: true);
      return;
    }
    await ref.read(configsProvider.notifier).select(id);
  }

  Future<void> _confirmDeleteSub(Subscription sub) async {
    final ok = await showPointDialog<bool>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (ctx) => GlassAlertDialog(
          shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: Colors.white.withOpacity(0.1)),
        ),
        title: Text('Удалить подписку «${sub.hoster}»?'),
        content: const Text('Её конфиги будут удалены из списка.',
            style: TextStyle(color: Colors.white70)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Отмена')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await ref.read(subscriptionsProvider.notifier).remove(sub.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final configsState = ref.watch(configsProvider);
    final subsState = ref.watch(subscriptionsProvider);
    final managedIds = subsState.managedIds;
    final plainConfigs = managedIds.isEmpty
        ? configsState.items
        : configsState.items
            .where((c) => !managedIds.contains(c.id))
            .toList(growable: false);
    final vpn = ref.watch(vpnProvider);
    ConfigItem? activeConfig;
    for (final config in configsState.items) {
      if (config.id == vpn.configId) {
        activeConfig = config;
        break;
      }
    }
    final tunChecking = vpn.state == 'checking' && vpn.message == 'Проверка TUN';
    final visuallyConnected = vpn.connected || tunChecking;
    final showTraffic = vpn.connected &&
        (activeConfig?.isTots == true || vpn.rxBytes > 0 || vpn.txBytes > 0 ||
            vpn.rxRate > 0 || vpn.txRate > 0);

    final content = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (!kIsWeb &&
                  (defaultTargetPlatform == TargetPlatform.android ||
                      defaultTargetPlatform == TargetPlatform.iOS)) ...[
                _QrButton(onTap: _showQrScanner),
                const SizedBox(width: 10),
              ],
              const ThemePickerButton(),
              const SizedBox(width: 10),
              _AddButton(onTap: _showAddDialog),
            ],
          ),
        ),
        Expanded(
          child: SnowDrifts(surfaces: _snow, child: Center(
            child: SingleChildScrollView(
              clipBehavior: Clip.hardEdge,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  MoonButton(key: _snow.moon, connected: visuallyConnected, onTap: _toggle),
                  const SizedBox(height: 20),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 220),
                    switchInCurve: Curves.easeOut,
                    switchOutCurve: Curves.easeIn,
                    child: Column(
                      key: ValueKey('${vpn.state}:${vpn.message}'),
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            if (!tunChecking &&
                                (vpn.state == 'connecting' ||
                                    vpn.state == 'checking' ||
                                    vpn.state == 'disconnecting')) ...[
                              SizedBox(
                                width: 13,
                                height: 13,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    vpn.state == 'disconnecting'
                                        ? Colors.white70
                                        : const Color(0xFFE5484D),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 9),
                            ],
                            Text(
                              visuallyConnected
                                  // Android auto-sleep keeps the core alive with
                                  // the TUN detached and reports it through
                                  // `message` ("Туннель спит", "Возвращаю
                                  // туннель"); show whatever the backend says
                                  // instead of a misleading "Подключено".
                                  ? vpnConnectedLabel(vpn.message)
                                  : (vpn.state == 'checking'
                                      ? 'Проверка...'
                                      : (vpn.state == 'connecting'
                                              ? 'Подключение'
                                              : (vpn.state == 'disconnecting'
                                                  ? 'Отключение...'
                                                  : 'Отключено'))),
                              style: TextStyle(
                                fontSize: 16,
                                color: visuallyConnected
                                    ? const Color(0xFF7CFF9A)
                                    : Colors.white.withOpacity(0.6),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                        if (tunChecking) ...[
                          const SizedBox(height: 4),
                          Text(
                            'Проверка TUN',
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.white.withOpacity(0.5),
                              fontWeight: FontWeight.w400,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (showTraffic) ...[
                    const SizedBox(height: 14),
                    SnowCard.traffic(
                      child: Container(
                        key: _snow.traffic,
                        width: double.infinity,
                        constraints: const BoxConstraints(maxWidth: 400),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                        decoration: BoxDecoration(
                          color: Colors.white.withOpacity(0.045),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: Colors.white.withOpacity(0.08)),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: _TrafficValue(
                                    icon: Icons.south,
                                    label: 'Входящий',
                                    value: _formatTrafficRate(vpn.rxRate),
                                    color: const Color(0xFF7CFF9A),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: _TrafficValue(
                                    icon: Icons.north,
                                    label: 'Исходящий',
                                    value: _formatTrafficRate(vpn.txRate),
                                    color: const Color(0xFF91B8FF),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 9),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '↓ ${_formatTrafficBytes(vpn.rxBytes)}',
                                    style: TextStyle(fontSize: 11, color: Colors.white.withOpacity(0.58)),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    '↑ ${_formatTrafficBytes(vpn.txBytes)}',
                                    textAlign: TextAlign.end,
                                    style: TextStyle(fontSize: 11, color: Colors.white.withOpacity(0.58)),
                                  ),
                                ),
                              ],
                            ),
                            if (activeConfig?.isTots == true) ...[
                              const SizedBox(height: 7),
                              Divider(height: 1, color: Colors.white.withOpacity(0.08)),
                              const SizedBox(height: 7),
                              Row(
                                children: [
                                  Icon(Icons.hub_outlined, size: 13, color: Colors.white.withOpacity(0.55)),
                                  const SizedBox(width: 6),
                                  Text(
                                    'ToTS Workers: ${vpn.workers}/${vpn.workersTarget}',
                                    style: TextStyle(fontSize: 11, color: Colors.white.withOpacity(0.62)),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 5),
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 3,
                                  children: [
                                    _ProviderWorkers(
                                        label: defaultTargetPlatform == TargetPlatform.iOS
                                            ? 'Мессенджер Паши'
                                            : 'VK',
                                        count: vpn.workersVk),
                                    _ProviderWorkers(
                                        label: defaultTargetPlatform == TargetPlatform.iOS
                                            ? 'Workspace Паши'
                                            : 'VK Workspace',
                                        count: vpn.workersVkWorkspace),
                                    _ProviderWorkers(
                                        label: defaultTargetPlatform == TargetPlatform.iOS
                                            ? 'Мессенджер, который ловит даже на парковке'
                                            : 'MAX',
                                        count: vpn.workersMax),
                                    _ProviderWorkers(label: 'Jazz', count: vpn.workersJazz),
                                  _ProviderWorkers(label: 'Ya Docs', count: vpn.workersYaDocs),
                                  _ProviderWorkers(label: 'Mail', count: vpn.workersMailDocs),
                                  _ProviderWorkers(label: 'Cups', count: vpn.workersCups),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 22),
                  SnowCard.profiles(
                    child: ConfigSelector(
                      key: _snow.profiles,
                      configs: plainConfigs,
                      selectedId: configsState.selectedId,
                      subscriptions: subsState.items,
                      expandedSubs: subsState.expanded,
                      refreshingSubs: subsState.refreshing,
                      onRefreshSubs: _refreshSubscriptions,
                      measuringPings: _measuringPings,
                      attemptedPings: _attemptedPings,
                      activeProfileOnly: vpn.connected,
                      pings: _profilePings,
                      onMeasurePings: _measureAllPings,
                      onToggleSub: (s) => ref
                          .read(subscriptionsProvider.notifier)
                          .toggleExpanded(s.id),
                      onOpenSubControl: _openSubControl,
                      onDeleteSub: _confirmDeleteSub,
                      onSelectSubConfig: _selectSubConfig,
                      onSelect: (cfg) =>
                          ref.read(configsProvider.notifier).select(cfg.id),
                      onDelete: _confirmDelete,
                      loaded: configsState.loaded,
                      loading: configsState.loading,
                      error: configsState.loadError,
                      onRetry: () =>
                          ref.read(configsProvider.notifier).reload(),
                    ),
                  ),
                ],
              ),
            ),
          )),
        ),
        const SizedBox(height: 8),
      ],
    );
    // Child controls win taps; the remaining page acts as the background.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: configsState.selectedId == null
          ? null
          : () => ref.read(configsProvider.notifier).select(null),
      child: content,
    );
  }
}

class _QrButton extends StatefulWidget {
  final VoidCallback onTap;
  const _QrButton({required this.onTap});

  @override
  State<_QrButton> createState() => _QrButtonState();
}

class _QrButtonState extends State<_QrButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: Semantics(
        label: 'Сканировать QR-код',
        button: true,
        child: GestureDetector(
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white.withOpacity(_hover ? 0.14 : 0.07),
              border: Border.all(
                color: Theme.of(context).colorScheme.primary
                    .withOpacity(_hover ? 0.72 : 0.42),
              ),
            ),
            child: const Icon(
              Icons.qr_code_scanner_rounded,
              size: 22,
              color: Color(0xFFF7FBF8),
            ),
          ),
        ),
      ),
    );
  }
}

class _AddButton extends StatefulWidget {
  final VoidCallback onTap;
  const _AddButton({required this.onTap});

  @override
  State<_AddButton> createState() => _AddButtonState();
}

class _AddButtonState extends State<_AddButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: Semantics(
        label: 'Добавить конфигурацию',
        button: true,
        container: true,
        child: GestureDetector(
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: AnimatedScale(
          scale: _hover ? 0.92 : 1.0,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white.withOpacity(_hover ? 0.16 : 0.08),
              border: Border.all(
                color: Colors.white.withOpacity(_hover ? 0.28 : 0.14),
                width: 1,
              ),
              boxShadow: [
                BoxShadow(
                  color: Theme.of(context).colorScheme.primary
                      .withOpacity(_hover ? 0.35 : 0.0),
                  blurRadius: 18,
                  spreadRadius: 2,
                ),
              ],
            ),
            child: const Icon(Icons.add, size: 24, color: Colors.white),
          ),
          ),
        ),
      ),
    );
  }
}


class _TrafficValue extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final Color color;

  const _TrafficValue({
    required this.icon,
    required this.label,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 15, color: color),
        const SizedBox(width: 7),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: TextStyle(fontSize: 10, color: Colors.white.withOpacity(0.52))),
              const SizedBox(height: 2),
              Text(value, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: color)),
            ],
          ),
        ),
      ],
    );
  }
}


class _ProviderWorkers extends StatelessWidget {
  final String label;
  final int count;

  const _ProviderWorkers({required this.label, required this.count});

  @override
  Widget build(BuildContext context) => Text(
        '$label $count',
        style: TextStyle(fontSize: 10, color: Colors.white.withOpacity(0.48)),
      );
}
