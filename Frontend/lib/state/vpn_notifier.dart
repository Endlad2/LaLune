// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api_exception.dart';
import '../api/sse_client.dart';
import '../models/config_item.dart';
import '../models/vpn_status.dart';
import '../utils/mrtt_max_turn.dart';
import '../utils/wb_chat_session.dart';
import 'configs_notifier.dart';
import 'providers.dart';
import 'settings_notifier.dart';

class VpnNotifier extends StateNotifier<VpnStatus> {
  final Ref _ref;
  Timer? _poll;
  SseClient? _sse;
  StreamSubscription<String>? _baseUrlSub;
  StreamSubscription<String>? _wbSessionSub;
  bool _reconnectingForSession = false;
  bool _refreshInFlight = false;
  bool _settingsReloadTried = false;
  DateTime? _connectingSince;
  DateTime? _disconnectingSince;

  static const _connectTransitionStates = {
    'connecting',
    'checking',
  };

  bool _isConnectTransition(String value) =>
      _connectTransitionStates.contains(value);

  /// Скрытый WebView MAX (Android) или помощник MAX на десктопе. На iOS TURN
  /// получает само ядро ToTS.
  void _syncMaxBridge(bool start) {
    if (Platform.isAndroid) {
      var shouldRun = false;
      if (start) {
        final config = _activeConfig();
        shouldRun = config == null || config.isTots || config.isMrtt;
      }
      const channel = MethodChannel('com.lalune/native');
      channel
          .invokeMethod<void>(shouldRun ? 'startMaxTurn' : 'stopMaxTurn')
          .catchError((Object _) {});
      return;
    }
    unawaited(_syncDesktopMaxTurn(start));
  }

  /// Конфиг, к которому относится текущее подключение.
  ConfigItem? _activeConfig() {
    final configs = _ref.read(configsProvider);
    final id = state.configId != 0 ? state.configId : configs.selectedId;
    if (id == null) return null;
    for (final item in configs.items) {
      if (item.id == id) return item;
    }
    return null;
  }

  /// MRTT с личным MAX: помощник lalune-max-turn держит max-turn.json, пока
  /// поднят туннель. Бэкенд сам ждёт этот файл, дополнительных запросов нет.
  Future<void> _syncDesktopMaxTurn(bool start) async {
    if (!(Platform.isLinux || Platform.isWindows || Platform.isMacOS)) return;
    if (!start) {
      _settingsReloadTried = false;
      await MrttMaxTurn.instance.stop();
      return;
    }
    final config = _activeConfig();
    if (config == null || !config.isMrtt) return;
    var enabled = _ref.read(settingsProvider).data.mrttMaxEnabled;
    if (!enabled && !_settingsReloadTried) {
      // Настройки читает только страница настроек, поэтому при подключении
      // сразу после запуска приложения их нужно загрузить.
      _settingsReloadTried = true;
      await _ref.read(settingsProvider.notifier).reload();
      enabled = _ref.read(settingsProvider).data.mrttMaxEnabled;
    }
    if (!enabled) return;
    await MrttMaxTurn.instance.start();
  }

  VpnNotifier(this._ref) : super(VpnStatus.empty) {
    _startPolling();
    _startSse();

    final api = _ref.read(apiClientProvider);
    _baseUrlSub = api.baseUrlChanges.listen((_) {
      // Переподключаем SSE на новый хост и обновляем статус.
      _sse?.dispose();
      _sse = null;
      _startSse();
      _refresh();
    });
    // Сессия ВБ Чата сохранилась автоматически (страница настроек
    // конфиденциальности открыта в браузере). Ядро читает файл при запуске,
    // поэтому активный ToTS-туннель перезапускается и сразу импортирует её.
    _wbSessionSub = wbChatSessionSaved.stream.listen((_) {
      unawaited(_adoptSavedWbSession());
    });
  }

  /// Перезапуск активного ToTS-подключения после автосохранения сессии.
  Future<void> _adoptSavedWbSession() async {
    if (_reconnectingForSession || !state.connected) return;
    final id = state.configId;
    if (id == 0) return;
    ConfigItem? config;
    for (final item in _ref.read(configsProvider).items) {
      if (item.id == id) {
        config = item;
        break;
      }
    }
    if (config == null || !config.isTots) return;
    _reconnectingForSession = true;
    try {
      await disconnect();
      await connect(id);
    } finally {
      _reconnectingForSession = false;
    }
  }

  void _startPolling() {
    _poll = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
    _refresh();
  }

  void _startSse() {
    final api = _ref.read(apiClientProvider);
    _sse = SseClient(
      uriProvider: () => Uri(
        scheme: 'http',
        host: api.host,
        port: api.port,
        path: '/events',
      ),
      baseUrlChanges: api.baseUrlChanges,
    );
    _sse!.stream.listen((ev) {
      if (ev.type == 'status') {
        final connected = (ev.data['connected'] ?? false) as bool;
        final reportedState = (ev.data['state'] ??
                (connected ? 'connected' : 'disconnected'))
            .toString();
        final message = (ev.data['message'] ?? '').toString();

        // Ignore only a truly stale disconnected event during the initial
        // hand-off. Explicit backend transition states must reach the UI.
        if (!connected &&
            reportedState == 'disconnected' &&
            _isTransitionPending(_connectingSince)) {
          return;
        }
        if (connected) {
          _connectingSince = null;
          _syncMaxBridge(true);
        } else if (_isConnectTransition(reportedState)) {
          // Ядро уже поднимается и ждёт max-turn.json, поэтому скрытый WebView
          // открывается сразу, а не после первого «connected».
          _syncMaxBridge(true);
        } else {
          _syncMaxBridge(false);
        }
        if (!connected && !_isConnectTransition(reportedState)) {
          _disconnectingSince = null;
        }
        state = state.copyWith(
          state: reportedState,
          connected: connected,
          message: message,
        );
      } else if (ev.type == 'event' && ev.data['name'] == 'tun_ready') {
        _refresh();
      } else if (ev.type == 'event' && ev.data['name'] == 'max_binding_open' && api.isLocalhost) {
        _ref.read(maxBindingRequestsProvider.notifier).state++;
      }
    });
    _sse!.connect();
  }

  bool _isTransitionPending(DateTime? since) {
    return since != null &&
        DateTime.now().difference(since) < const Duration(seconds: 20);
  }

  Future<void> _refresh() async {
    if (_refreshInFlight) return;
    _refreshInFlight = true;
    final api = _ref.read(apiClientProvider);
    try {
      final j = await api.getJson('/vpn/status');
      final next = VpnStatus.fromJson(j);
      if (Platform.isAndroid &&
          api.isLocalhost &&
          (next.connected || _isConnectTransition(next.state))) {
        // A VPN started before the first SSE subscription still needs its WebView.
        _syncMaxBridge(true);
      }

      if (next.connected) {
        _connectingSince = null;
        _disconnectingSince = null;
        state = next;
      } else if (_isConnectTransition(next.state)) {
        // Backend owns the detailed startup state machine (Подключение ->
        // Проверка), so preserve it verbatim.
        state = next;
      } else if (_isTransitionPending(_connectingSince)) {
        // Keep the initial transitional UI only while the backend still reports
        // a plain disconnected state.
        state = state.copyWith(
          state: 'connecting',
          connected: false,
          message: next.message.isNotEmpty ? next.message : state.message,
        );
      } else if (_isTransitionPending(_disconnectingSince)) {
        state = state.copyWith(
          state: 'disconnecting',
          connected: false,
          message: state.message,
        );
      } else {
        _connectingSince = null;
        _disconnectingSince = null;
        state = next;
      }
    } catch (_) {
      // backend offline — оставляем как есть
    } finally {
      _refreshInFlight = false;
    }
  }

  Future<bool> connect(int configId) async {
    final api = _ref.read(apiClientProvider);
    _connectingSince = DateTime.now();
    _disconnectingSince = null;
    state = VpnStatus(
      state: 'connecting',
      connected: false,
      configId: configId,
      message: 'Подключение',
    );
    try {
      // iOS may need up to 60 seconds to receive the tunnel configuration
      // from the embedded core. The default API timeout is 30 seconds, which
      // made the UI abandon a still-running startup and report a false timeout.
      await api.postJson(
        '/vpn/connect',
        {'configId': configId},
        timeout: const Duration(seconds: 110),
      );
      unawaited(_refresh());
      return true;
    } catch (e) {
      _connectingSince = null;
      final message = e is ApiException
          ? e.message
          : 'Ошибка подключения';
      state = VpnStatus(
        state: 'error',
        connected: false,
        configId: configId,
        message: message,
      );
      return false;
    }
  }

  Future<bool> disconnect() async {
    final api = _ref.read(apiClientProvider);
    _disconnectingSince = DateTime.now();
    _connectingSince = null;
    state = VpnStatus(
      state: 'disconnecting',
      connected: false,
      configId: state.configId,
      message: 'Отключение...',
    );
    try {
      await api.postJson('/vpn/disconnect', {});
      _disconnectingSince = null;
      state = VpnStatus.empty;
      return true;
    } catch (_) {
      _disconnectingSince = null;
      unawaited(_refresh());
      return false;
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _sse?.dispose();
    _baseUrlSub?.cancel();
    _wbSessionSub?.cancel();
    unawaited(MrttMaxTurn.instance.stop());
    super.dispose();
  }
}

final maxBindingRequestsProvider = StateProvider<int>((ref) => 0);

final vpnProvider = StateNotifierProvider<VpnNotifier, VpnStatus>((ref) {
  return VpnNotifier(ref);
});
