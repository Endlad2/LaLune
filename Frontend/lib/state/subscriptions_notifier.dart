// SPDX-License-Identifier: Apache-2.0
//
// Подписки LaLuneSUB: хранение, обновление, выбор конфига и учёт трафика.
//
// Конфиги подписки живут в самом приложении. Когда пользователь выбирает один
// из них, он «материализуется» в backend (POST /configs) и подключение идёт
// обычным путём. Эти служебные конфиги скрываются из списка обычных.
//
// Трафик считается по реальным счётчикам туннеля (/vpn/stats) и только пока
// подключён конфиг именно этой подписки.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_exception.dart';
import '../api/soar_subscription.dart';
import '../models/soar_config.dart';
import '../models/subscription.dart';
import 'configs_notifier.dart';
import 'providers.dart';
import 'vpn_notifier.dart';

const _prefsKey = 'lalune_subscriptions_v1';

class SubscriptionsState {
  final List<Subscription> items;
  final Set<String> expanded;
  final bool refreshing;

  const SubscriptionsState({
    this.items = const [],
    this.expanded = const {},
    this.refreshing = false,
  });

  SubscriptionsState copyWith({
    List<Subscription>? items,
    Set<String>? expanded,
    bool? refreshing,
  }) =>
      SubscriptionsState(
        items: items ?? this.items,
        expanded: expanded ?? this.expanded,
        refreshing: refreshing ?? this.refreshing,
      );

  /// id служебных backend-конфигов подписок (скрываются из списка обычных).
  Set<int> get managedIds => {
        for (final s in items) ...s.backendIds.values,
      };

  /// Подписка, которой принадлежит backend-конфиг.
  Subscription? ownerOf(int backendId) {
    for (final s in items) {
      if (s.backendIds.values.contains(backendId)) return s;
    }
    return null;
  }
}

class SubscriptionsNotifier extends StateNotifier<SubscriptionsState> {
  final Ref _ref;
  final http.Client? _httpClient;
  Timer? _tracker;
  Timer? _saveDebounce;
  Future<void> _saveQueue = Future<void>.value();

  /// Подписка, по конфигу которой запущено текущее подключение (null — нет).
  String? _activeSubId;
  int? _activeConfigId;
  String _activeSessionId = '';
  int _lastRx = 0;
  int _lastTx = 0;
  int _connectionGeneration = 0;
  bool _tracking = false;
  Completer<void>? _trackCompletion;

  SubscriptionsNotifier(this._ref, {http.Client? httpClient, bool autoLoad = true})
      : _httpClient = httpClient,
        super(const SubscriptionsState()) {
    _tracker = Timer.periodic(const Duration(seconds: 5), (_) => _trackTraffic());
    if (autoLoad) _load();
  }

  // ---------------------------------------------------------------- storage

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final list = (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => Subscription.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      if (!mounted) return;
      state = state.copyWith(items: list);
      // Тихо обновляем при старте приложения.
      unawaited(refreshAll(silent: true));
    } catch (_) {
      // повреждённое хранилище не должно ломать запуск
    }
  }

  Future<void> _save() {
    // Capture before awaiting, and serialize writes so an older asynchronous
    // save cannot overwrite a newer traffic snapshot.
    final snapshot = jsonEncode(state.items.map((s) => s.toJson()).toList());
    _saveQueue = _saveQueue.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_prefsKey, snapshot);
      } catch (_) {}
    });
    return _saveQueue;
  }

  void _saveSoon() {
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(seconds: 3), _save);
  }

  // ----------------------------------------------------------------- actions

  /// Добавляет подписку. Возвращает текст ошибки или null при успехе.
  Future<String?> add(String input) async {
    final source = stripSubscriptionPrefix(input);
    try {
      final text = await _fetch(source);
      final sub = parseLaLuneSub(text,
          source: source, previous: _byId(subscriptionIdFor(source)));
      final others =
          state.items.where((s) => s.id != sub.id).toList(growable: true);
      state = state.copyWith(
        items: [...others, sub],
        expanded: {...state.expanded, sub.id},
      );
      await _save();
      return null;
    } on SubscriptionFormatException catch (e) {
      return e.message;
    } catch (e) {
      return 'Не удалось добавить подписку: $e';
    }
  }

  /// Заново обращается к серверу / data:-URL за JSON каждой подписки.
  Future<void> refreshAll({bool silent = false}) async {
    if (state.refreshing || state.items.isEmpty) return;
    state = state.copyWith(refreshing: true);
    final initial = List<Subscription>.of(state.items);
    for (final old in initial) {
      try {
        final text = await _fetch(old.source);
        if (!mounted) return;
        // Traffic or configuration mappings may have changed while the request
        // was in flight. Never overwrite those changes with the old snapshot.
        final current = _byId(old.id);
        if (current == null) continue;
        var fresh = parseLaLuneSub(text, source: old.source, previous: current);
        // Конфиги, которых больше нет в подписке, убираем из backend.
        final removed = current.backendIds.entries
            .where((e) => !fresh.configs.any((c) => c.key == e.key)).toList();
        final vpn = _ref.read(vpnProvider);
        final activeId = vpn.connected || _isTransition(vpn.state)
            ? vpn.configId
            : null;
        for (final e in removed) {
          if (e.value == activeId ||
              (activeId == 0 && (vpn.connected || _isTransition(vpn.state))) ||
              (_activeSubId == current.id &&
                  (vpn.connected || _isTransition(vpn.state)))) {
            // Keep the backend profile hidden and associated with its owner
            // until the active connection has stopped.
            fresh = fresh.copyWith(backendIds: {...fresh.backendIds, e.key: e.value});
            continue;
          }
          if (!await _deleteBackendConfig(e.value)) {
            fresh = fresh.copyWith(backendIds: {...fresh.backendIds, e.key: e.value});
          }
        }
        if (!mounted) return;
        final latest = _byId(old.id);
        if (latest == null) continue;
        final validKeys = fresh.configs.map((c) => c.key).toSet();
        final mergedIds = {...fresh.backendIds};
        for (final entry in latest.backendIds.entries) {
          if (validKeys.contains(entry.key)) mergedIds[entry.key] = entry.value;
        }
        _replace(fresh.copyWith(usedBytes: latest.usedBytes,
            receivedBytes: latest.receivedBytes, sentBytes: latest.sentBytes,
            trafficSessionId: latest.trafficSessionId,
            trafficConfigId: latest.trafficConfigId,
            trafficCheckpointRx: latest.trafficCheckpointRx,
            trafficCheckpointTx: latest.trafficCheckpointTx,
            backendIds: mergedIds));
      } catch (e) {
        // сервер недоступен: оставляем прежние данные, показываем ошибку
        if (!mounted) return;
        final current = _byId(old.id);
        if (current != null) {
          _replace(current.copyWith(
              error: e is SubscriptionFormatException ? e.message : 'Нет связи с сервером подписки'));
        }
      }
    }
    if (!mounted) return;
    state = state.copyWith(refreshing: false);
    await _save();
    // Список backend мог измениться (удалили устаревшие служебные конфиги).
    unawaited(_ref.read(configsProvider.notifier).reload());
  }

  Future<void> remove(String id) async {
    final sub = _byId(id);
    if (sub == null) return;
    for (final backendId in sub.backendIds.values) {
      await _deleteBackendConfig(backendId);
    }
    state = state.copyWith(
      items: state.items.where((s) => s.id != id).toList(),
      expanded: {...state.expanded}..remove(id),
    );
    await _save();
    unawaited(_ref.read(configsProvider.notifier).reload());
  }

  void toggleExpanded(String id) {
    final next = {...state.expanded};
    if (!next.remove(id)) next.add(id);
    state = state.copyWith(expanded: next);
  }

  /// Гарантирует, что конфиг подписки есть в backend, и возвращает его id.
  Future<int?> materialize(Subscription sub, SubConfig config) async {
    final api = _ref.read(apiClientProvider);
    var existing = sub.backendIds[config.key];
    if (existing != null) {
      // Мог быть удалён вручную/после сброса данных — проверяем.
      try {
        final list = await api.getJsonList('/configs');
        final alive = list.any((e) => e is Map && (e['id'] as num?)?.toInt() == existing);
        if (alive) return existing;
      } catch (_) {
        return existing;
      }
    }
    try {
      final resp = await api.postJson('/configs', {
        'link': config.config,
        'protocol': config.protocol,
        'name': config.name,
      });
      final id = (resp['id'] as num?)?.toInt();
      if (id == null) return null;
      final latest = _byId(sub.id);
      if (latest == null) return null;
      final ids = {...latest.backendIds, config.key: id};
      _replace(latest.copyWith(backendIds: ids));
      await _save();
      await _ref.read(configsProvider.notifier).reload();
      return id;
    } on ApiException {
      return null;
    }
  }

  // ----------------------------------------------------------------- traffic

  /// Вызывается при нажатии «Подключить»: учёт трафика пойдёт на эту подписку.
  void beginConnection(String? subId, {int? configId}) {
    _activeSubId = subId;
    _activeConfigId = subId == null ? null : configId;
    _activeSessionId = '';
    _lastRx = 0;
    _lastTx = 0;
    _connectionGeneration++;
  }

  /// Best-effort final sample before the backend tears the tunnel down.
  Future<void> flushTraffic() async {
    final pending = _trackCompletion;
    if (pending != null) await pending.future;
    await _trackTraffic();
  }

  Future<void> _trackTraffic() async {
    if (_tracking) return;
    if (_activeSubId == null &&
        !state.items.any((subscription) => subscription.backendIds.isNotEmpty)) {
      return;
    }
    final vpn = _ref.read(vpnProvider);
    var subId = _activeSubId;
    if (vpn.connected) {
      if (subId != null && vpn.configId > 0 && _activeConfigId != null &&
          _activeConfigId != vpn.configId) {
        // A connection changed outside this UI. Never attribute its counters
        // to the previous configuration, even within the same subscription.
        _activeSubId = null;
        _activeConfigId = null;
        _activeSessionId = '';
        _lastRx = 0;
        _lastTx = 0;
        _connectionGeneration++;
        subId = null;
      }
      // The VPN service can outlive the UI process. Recover ownership from
      // the active backend config and only reuse a persisted checkpoint if
      // the backend confirms the same tunnel session.
      final resuming = subId == null;
      if (resuming) {
        if (vpn.configId <= 0) return;
        subId = state.ownerOf(vpn.configId)?.id;
        if (subId == null) return;
      }
      final ownerId = subId;
      if (ownerId == null) return;
      final configId = vpn.configId;
      final completion = Completer<void>();
      try {
        _tracking = true;
        _trackCompletion = completion;
        final generation = _connectionGeneration;
        final j = await _ref.read(apiClientProvider).getJson('/vpn/stats');
        if (!mounted || generation != _connectionGeneration) return;
        final currentVpn = _ref.read(vpnProvider);
        if (!currentVpn.connected ||
            (configId > 0 && currentVpn.configId != configId)) return;
        final rx = ((j['rxBytes'] as num?) ?? 0).toInt();
        final tx = ((j['txBytes'] as num?) ?? 0).toInt();
        if (rx < 0 || tx < 0) return;
        final sessionId = (j['sessionId'] is String) ? j['sessionId'] as String : '';
        final sub = _byId(ownerId);
        if (sub == null) return;
        if (resuming) {
          if (_activeSubId != null || state.ownerOf(configId)?.id != ownerId) {
            return;
          }
          _activeSubId = ownerId;
          _activeConfigId = configId;
          final canResume = sessionId.isNotEmpty &&
              sessionId == sub.trafficSessionId && configId == sub.trafficConfigId &&
              rx >= sub.trafficCheckpointRx && tx >= sub.trafficCheckpointTx &&
              sub.trafficCheckpointRx >= 0 && sub.trafficCheckpointTx >= 0;
          _lastRx = canResume ? sub.trafficCheckpointRx : rx;
          _lastTx = canResume ? sub.trafficCheckpointTx : tx;
        } else if (sessionId.isNotEmpty && _activeSessionId.isNotEmpty &&
            sessionId != _activeSessionId) {
          // The backend restarted the tunnel while the same config remained
          // selected. Its counters belong to a new session.
          _lastRx = 0;
          _lastTx = 0;
        }
        if (sessionId.isNotEmpty) _activeSessionId = sessionId;
        final rxDelta = trafficDelta(_lastRx, rx);
        final txDelta = trafficDelta(_lastTx, tx);
        _lastRx = rx;
        _lastTx = tx;
        final checkpointChanged = sessionId.isNotEmpty && configId > 0 &&
            (sessionId != sub.trafficSessionId || configId != sub.trafficConfigId ||
             rx != sub.trafficCheckpointRx || tx != sub.trafficCheckpointTx);
        if (rxDelta != 0 || txDelta != 0 || checkpointChanged) {
          _replace(sub.copyWith(
            usedBytes: sub.usedBytes + rxDelta + txDelta,
            receivedBytes: sub.receivedBytes + rxDelta,
            sentBytes: sub.sentBytes + txDelta,
            trafficSessionId: checkpointChanged ? sessionId : null,
            trafficConfigId: checkpointChanged ? configId : null,
            trafficCheckpointRx: checkpointChanged ? rx : null,
            trafficCheckpointTx: checkpointChanged ? tx : null,
          ));
          _saveSoon();
        }
      } catch (_) {} finally {
        _tracking = false;
        if (identical(_trackCompletion, completion)) _trackCompletion = null;
        completion.complete();
      }
    } else if (subId != null && !_isTransition(vpn.state)) {
      // отключились — следующее подключение начнёт новый учёт
      _activeSubId = null;
      _activeConfigId = null;
      _activeSessionId = '';
      _lastRx = 0;
      _lastTx = 0;
      _connectionGeneration++;
      unawaited(_pruneRetiredConfigs(subId));
    }
  }

  bool _isTransition(String s) =>
      s == 'connecting' || s == 'checking' || s == 'disconnecting';

  /// Добавляет израсходованный трафик подписке (открыто для тестов).
  void addTraffic(String subId, int bytes) {
    final sub = _byId(subId);
    if (sub == null || bytes <= 0) return;
    _replace(sub.copyWith(usedBytes: sub.usedBytes + bytes));
    _saveSoon();
  }

  void addDirectionalTraffic(String subId, int rx, int tx) {
    final sub = _byId(subId);
    if (sub == null || rx < 0 || tx < 0 || rx + tx == 0) return;
    _replace(sub.copyWith(usedBytes: sub.usedBytes + rx + tx,
        receivedBytes: sub.receivedBytes + rx, sentBytes: sub.sentBytes + tx));
    _saveSoon();
  }

  // ----------------------------------------------------------------- helpers

  Future<String> _fetch(String source) {
    if (SoarSubscription.matches(source)) {
      return fetchSoarSubscription(
        SoarSubscription.parse(source),
        _ref.read(apiClientProvider),
      );
    }
    return fetchSubscriptionText(source, client: _httpClient);
  }

  Subscription? _byId(String id) {
    for (final s in state.items) {
      if (s.id == id) return s;
    }
    return null;
  }

  void _replace(Subscription next) {
    state = state.copyWith(
      items: [for (final s in state.items) s.id == next.id ? next : s],
    );
  }

  Future<void> _pruneRetiredConfigs(String subId) async {
    final sub = _byId(subId);
    if (sub == null) return;
    final valid = sub.configs.map((c) => c.key).toSet();
    for (final entry in sub.backendIds.entries.where((e) => !valid.contains(e.key))) {
      if (_activeSubId == subId) return;
      if (await _deleteBackendConfig(entry.value)) {
        if (!mounted) return;
        final latest = _byId(subId);
        if (latest == null || latest.backendIds[entry.key] != entry.value) continue;
        final ids = {...latest.backendIds}..remove(entry.key);
        _replace(latest.copyWith(backendIds: ids));
      }
    }
    if (mounted) await _save();
  }

  Future<bool> _deleteBackendConfig(int id) async {
    try {
      await _ref.read(apiClientProvider).deleteJson('/configs/$id');
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _tracker?.cancel();
    if (_saveDebounce?.isActive ?? false) unawaited(_save());
    _saveDebounce?.cancel();
    super.dispose();
  }
}

final subscriptionsProvider =
    StateNotifierProvider<SubscriptionsNotifier, SubscriptionsState>((ref) {
  return SubscriptionsNotifier(ref);
});
