// SPDX-License-Identifier: Apache-2.0
//
// Настройки. deviceId удалён — новый CSQTT его не использует.
//
// ВАЖНО (исправление):
//   - vkHashes теперь ВСЕГДА берётся из `_vkHashesCtl.text` при сохранении,
//     а не подменяется на _selectedConfig.hashes. Иначе введённые вручную
//     хеши не сохранялись при переходе на другую вкладку.
//   - При загрузке: если у выбранного конфига хеши непустые — берём их,
//     иначе берём settings.vkHashes.

import '../widgets/deploy_panel_dialog.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;

import '../widgets/glass_dialog.dart';
import '../widgets/glass_select.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/dns_profile.dart';
import '../models/config_item.dart';
import '../models/router_info.dart';
import '../models/settings.dart';
import '../models/vk_token_state.dart';
import '../state/configs_notifier.dart';
import '../state/providers.dart';
import '../state/router_notifier.dart';
import '../state/settings_notifier.dart';
import '../state/vk_notifier.dart';
import '../utils/routing_rules.dart';
import '../widgets/confirm_dialog.dart';
import '../widgets/glass_card.dart';
import '../widgets/input_row.dart';
import '../widgets/openwrt_install_modal.dart';
import '../widgets/server_install_dialog.dart';
import '../api/server_ssh_install.dart';
import '../widgets/server_ssh_dialog.dart';
import '../state/server_install_job.dart';
import '../widgets/saved_servers_dialog.dart';
import '../state/saved_servers.dart';
import '../widgets/router_modal.dart';
import '../widgets/toast.dart';
import '../widgets/vk_login_dialog.dart';
import '../widgets/wb_chat_session_actions.dart';
import '../widgets/max_binding_actions.dart';
import '../widgets/binding_import_export.dart';
import '../widgets/point_dialog.dart';

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  bool _panelTab = false;
  Settings _s = Settings();
  final _dnsAddressCtl = TextEditingController();
  final _autoDnsAddress = {
    for (final type in const ['doq', 'doh', 'dot', 'dns'])
      type: TextEditingController(),
  };
  final _disabledAutoDns = <String>{};

  String _dnsType = 'dns';
  bool _dnsDirty = false;

  void _loadDnsProfile(Settings settings, ConfigItem? config) {
    final entry = settings.dnsProfiles[config?.id.toString()];
    final rawType = entry is Map ? entry['dns_type'] : null;
    final type = rawType is String && dnsTypeNames.containsKey(rawType)
        ? rawType
        : 'dns';
    final rawAddress = entry is Map ? entry['dns_address'] : null;
    _dnsType = type;
    _dnsAddressCtl.text = rawAddress is String && rawAddress.isNotEmpty
        ? rawAddress
        : defaultDnsAddress(type);
    final auto = entry is Map ? entry['dns_auto'] : null;
    _disabledAutoDns.clear();
    for (final option in _autoDnsAddress.entries) {
      final value = auto is Map ? auto[option.key] : null;
      if (value is String && value.isEmpty) _disabledAutoDns.add(option.key);
      option.value.text = value is String && value.isNotEmpty
          ? value
          : defaultDnsAddress(option.key);
    }
    _dnsDirty = false;
  }

  bool _supportsDns(Settings settings) {
    var protocol = _selectedConfig?.protocol.toLowerCase();
    if (protocol?.startsWith('csqtt ') == true) protocol = 'csqtt';
    final protocols = settings.dnsSupportedProtocols;
    return protocol != null &&
        (protocols == null ||
            protocols.any((p) => p.toLowerCase() == protocol)) &&
        settings.dnsSupportedTypes.any(dnsTypeNames.containsKey);
  }

  Widget _buildDnsBlock(List<String> supported) {
    final available = dnsTypeNames.keys.where(supported.contains).toList();
    final selectedType = available.contains(_dnsType)
        ? _dnsType
        : available.first;
    final presets = dnsPresets[selectedType] ?? const <String, String>{};
    final savedAvailable = selectedType == _dnsType;
    final address = savedAvailable ? _dnsAddressCtl.text.trim() : '';
    final options = [...presets.keys, 'Свой адрес'];
    final presetLabel =
        presets.entries
            .where((entry) => entry.value == address)
            .map((entry) => entry.key)
            .firstOrNull ??
        options.last;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('DNS для выбранного профиля'),
        if (!savedAvailable)
          const Text('Сохранённый тип DNS недоступен для этого подключения.'),
        const SizedBox(height: 8),
        GlassSelectField(
          title: 'Тип DNS',
          value: dnsTypeNames[selectedType]!,
          items: available.map((type) => dnsTypeNames[type]!).toList(),
          onChanged: (label) {
            final type = available.firstWhere(
              (type) => dnsTypeNames[type] == label,
            );
            setState(() {
              _dnsType = type;
              _dnsAddressCtl.text = defaultDnsAddress(type);
              _dnsDirty = true;
            });
            _markDirty();
          },
        ),
        if (selectedType == 'auto')
          ExpansionTile(
            title: const Text('Серверы для Авто'),
            subtitle: const Text('DoQ → DoH → DoT → DNS без шифрования'),
            children: [
              for (final option in _autoDnsAddress.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: [
                      Checkbox(
                        semanticLabel:
                            'Использовать ${dnsTypeNames[option.key]} в Авто',
                        value: !_disabledAutoDns.contains(option.key),
                        onChanged: (enabled) {
                          setState(() {
                            if (enabled == true) {
                              _disabledAutoDns.remove(option.key);
                            } else {
                              _disabledAutoDns.add(option.key);
                            }
                            _dnsDirty = true;
                          });
                          _markDirty();
                        },
                      ),
                      Expanded(
                        child: TextField(
                          controller: option.value,
                          enabled: !_disabledAutoDns.contains(option.key),
                          autocorrect: false,
                          enableSuggestions: false,
                          keyboardType: TextInputType.url,
                          decoration: InputDecoration(
                            labelText: dnsTypeNames[option.key],
                            hintText: defaultDnsAddress(option.key),
                          ),
                          onChanged: (_) {
                            setState(() => _dnsDirty = true);
                            _markDirty();
                          },
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        if (selectedType != 'auto') ...[
          const SizedBox(height: 8),
          GlassSelectField(
            title: 'DNS-сервер',
            value: presetLabel,
            items: options,
            onChanged: (label) {
              setState(() {
                _dnsType = selectedType;
                _dnsAddressCtl.text = presets[label] ?? '';
                _dnsDirty = true;
              });
              _markDirty();
            },
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _dnsAddressCtl,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              labelText: 'Адрес DNS',
              hintText: defaultDnsAddress(selectedType),
              errorText: _dnsDirty
                  ? validateDnsAddress(selectedType, address)
                  : null,
            ),
            onChanged: (_) {
              setState(() {
                _dnsType = selectedType;
                _dnsDirty = true;
              });
              _markDirty();
            },
          ),
        ],
      ],
    );
  }

  ConfigItem? _selectedConfig;
  bool _loading = true;
  bool _busy = false;
  bool _hashesDirty = false;

  final _peerCtl = TextEditingController();
  final _vkHashesCtl = TextEditingController();
  final _externalHashesUrlCtl = TextEditingController();
  final _passwordCtl = TextEditingController();
  final _workersCtl = TextEditingController();
  final _autoApiWorkersCtl = TextEditingController();
  final _clientIdsCtl = TextEditingController();
  final _deviceIdCtl = TextEditingController();

  // ToTS
  final _totsWorkersCtl = TextEditingController();
  final _totsMtuCtl = TextEditingController();
  final _totsVkPercentCtl = TextEditingController();
  final _totsJazzPercentCtl = TextEditingController();
  final _totsYaDocsPercentCtl = TextEditingController();
  final _totsMailDocsPercentCtl = TextEditingController();
  final _totsCupsPercentCtl = TextEditingController();
  final _totsWbChatPercentCtl = TextEditingController();
  final _totsMaxPercentCtl = TextEditingController();
  final _totsVkLinksCtl = TextEditingController();
  final _totsVkWorkspacePercentCtl = TextEditingController();
  final _totsJazzRoomCtl = TextEditingController();
  final _totsJazzDataCtl = TextEditingController();
  final _totsYaDocsDataCtl = TextEditingController();
  final _totsMailDocsDataCtl = TextEditingController();
  final _totsCupsDataCtl = TextEditingController();

  // WDTToR
  final _wdttWorkersCtl = TextEditingController();
  final _wdttLocalPortCtl = TextEditingController();
  final _wdttDeviceIdCtl = TextEditingController();

  // MRTT
  final _mrttWorkersCtl = TextEditingController();
  final _mrttDeviceIdCtl = TextEditingController();
  final _mrttTurnHostsCtl = TextEditingController();

  final _ipRoutingIpsCtl = TextEditingController();
  final _iosRoutingDomainsCtl = TextEditingController();
  final _desktopAppsCtl = TextEditingController();
  bool _rulesBusy = false;
  String _ipRoutingMode = 'blacklist';
  String _androidAppRoutingMode = 'blacklist';
  Set<String> _androidVpnApps = <String>{};
  List<Map<String, dynamic>> _installedApps = [];
  bool _loadingApps = false;
  bool get _isAndroid => defaultTargetPlatform == TargetPlatform.android;
  bool get _isIos => defaultTargetPlatform == TargetPlatform.iOS;
  bool get _isDesktop =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.macOS;

  String _authMode = 'manual';
  bool _enableSmartTunnel = false;
  bool _showCoreLogs = false;
  bool _shareVpn = false;
  bool _desktopSocks5Mode = false;
  bool _previewUpdates = false;

  bool get _isTots => _selectedConfig?.isTots == true;
  bool get _isWdtt => _selectedConfig?.isWdtt == true;
  bool get _isMrtt => _selectedConfig?.isMrtt == true;
  bool get _isJorey => _selectedConfig?.protocol.toLowerCase() == 'jorey';
  bool get _isRovs => _selectedConfig?.protocol.toLowerCase() == 'rovs';
  bool get _isCsqtt219 => _selectedConfig?.isCsqtt219 == true;

  @override
  void initState() {
    super.initState();
    if (_isAndroid) _updateKillSwitch();
    maxBinding.addListener(_onMaxBindingChanged);
    maxBinding.load().catchError((Object _) {});
    Future.microtask(_load);
  }

  void _onMaxBindingChanged() {
    if (!mounted) return;
    setState(() {});
    if (!_isIos || !maxBinding.bound) return;
    if (_isTots && !_s.totsMaxEnabled) {
      _setTotsProviderEnabled('max', true);
    } else if (_isMrtt && !_s.mrttMaxEnabled) {
      setState(() => _s = _s.copyWith(mrttMaxEnabled: true));
      _markDirty();
    }
  }

  @override
  void dispose() {
    _peerCtl.dispose();
    _vkHashesCtl.dispose();
    _externalHashesUrlCtl.dispose();
    _passwordCtl.dispose();
    _workersCtl.dispose();
    _autoApiWorkersCtl.dispose();
    _clientIdsCtl.dispose();
    _deviceIdCtl.dispose();
    _totsWorkersCtl.dispose();
    _totsMtuCtl.dispose();
    _totsVkPercentCtl.dispose();
    _totsJazzPercentCtl.dispose();
    _totsYaDocsPercentCtl.dispose();
    _totsMailDocsPercentCtl.dispose();
    _totsCupsPercentCtl.dispose();
    _totsWbChatPercentCtl.dispose();
    _totsMaxPercentCtl.dispose();
    maxBinding.removeListener(_onMaxBindingChanged);
    _totsVkLinksCtl.dispose();
    _totsVkWorkspacePercentCtl.dispose();
    _totsJazzRoomCtl.dispose();
    _totsJazzDataCtl.dispose();
    _totsYaDocsDataCtl.dispose();
    _totsMailDocsDataCtl.dispose();
    _totsCupsDataCtl.dispose();
    _wdttWorkersCtl.dispose();
    _wdttLocalPortCtl.dispose();
    _wdttDeviceIdCtl.dispose();
    _mrttWorkersCtl.dispose();
    _mrttDeviceIdCtl.dispose();
    _mrttTurnHostsCtl.dispose();
    _ipRoutingIpsCtl.dispose();
    _iosRoutingDomainsCtl.dispose();
    _desktopAppsCtl.dispose();
    _dnsAddressCtl.dispose();
    for (final controller in _autoDnsAddress.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    if (!mounted) return;
    final api = ref.read(apiClientProvider);
    final baseUrl = api.baseUrl;
    await Future.wait([
      ref.read(settingsProvider.notifier).reload(),
      ref.read(configsProvider.notifier).reload(),
    ]);
    if (!mounted || api.baseUrl != baseUrl) return;

    final stored = ref.read(settingsProvider).data;
    final cfg = ref.read(configsProvider).selected;
    final s = cfg?.protocol.toLowerCase() == 'rovs' ? stored.forRovs() : stored;

    _s = s;
    _selectedConfig = cfg;
    _loadDnsProfile(s, cfg);
    _hashesDirty = false;

    if (cfg != null) {
      _peerCtl.text = cfg.peer;
      _passwordCtl.text = cfg.password;
      // Хеши в настройках — самостоятельное значение. Не перезаписываем
      // сохранённый пользовательский ввод хешами выбранного конфига.
      _vkHashesCtl.text = s.vkHashes.isNotEmpty ? s.vkHashes : cfg.hashes;
    } else {
      _peerCtl.text = s.peer;
      _passwordCtl.text = s.password;
      _vkHashesCtl.text = s.vkHashes;
    }

    _workersCtl.text = s.workers.toString();
    _autoApiWorkersCtl.text = s.autoApiWorkers.toString();
    _clientIdsCtl.text = s.clientIds;
    _deviceIdCtl.text = s.deviceId;
    _authMode = s.authMode.isEmpty ? 'manual' : s.authMode;
    _externalHashesUrlCtl.text = s.externalHashesUrl;
    _enableSmartTunnel = s.enableSmartTunnel;
    _showCoreLogs = s.showCoreLogs;
    _shareVpn = s.shareVpn;
    _desktopSocks5Mode = s.desktopSocks5Mode;
    _previewUpdates = s.previewUpdates;
    _ipRoutingMode = _isDesktop ? 'blacklist' : s.ipRoutingMode;
    _ipRoutingIpsCtl.text = s.ipRoutingIps;
    _iosRoutingDomainsCtl.text = s.iosRoutingDomains;
    _desktopAppsCtl.text = s.androidVpnApps.join('\n');
    _androidAppRoutingMode = s.androidAppRoutingMode;
    _androidVpnApps = s.androidVpnApps.toSet();

    _totsWorkersCtl.text = s.totsWorkers.toString();
    _totsMtuCtl.text = (_totsConfigMtu ?? s.totsMtu).toString();
    _totsVkPercentCtl.text = s.totsVkPercent.toString();
    _totsJazzPercentCtl.text = s.totsJazzPercent.toString();
    _totsYaDocsPercentCtl.text = s.totsYaDocsPercent.toString();
    _totsMailDocsPercentCtl.text = s.totsMailDocsPercent.toString();
    _totsCupsPercentCtl.text = s.totsCupsPercent.toString();
    _totsWbChatPercentCtl.text = s.totsWbChatPercent.toString();
    _totsMaxPercentCtl.text = s.totsMaxPercent.toString();
    _totsVkLinksCtl.text = s.totsVkCallLinks;
    _totsVkWorkspacePercentCtl.text = s.totsVkWorkspacePercent.toString();
    _totsJazzRoomCtl.text = s.totsJazzRoomName;
    _totsJazzDataCtl.text = s.totsJazzData;
    _totsYaDocsDataCtl.text = s.totsYaDocsData;
    _totsMailDocsDataCtl.text = s.totsMailDocsData;
    _totsCupsDataCtl.text = s.totsCupsData;

    _wdttWorkersCtl.text = s.wdttWorkers.toString();
    _wdttLocalPortCtl.text = s.wdttLocalPort.toString();
    _wdttDeviceIdCtl.text = s.wdttDeviceId;

    _mrttWorkersCtl.text = s.mrttWorkers.toString();
    _mrttDeviceIdCtl.text = s.mrttDeviceId;
    _mrttTurnHostsCtl.text = s.mrttTurnHosts;
    setState(() => _loading = false);
  }

  void _syncSelectedConfigAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final cfg = ref.read(configsProvider).selected;
      if (_selectedConfig?.id == cfg?.id) return;
      if (_isRovs != (cfg?.protocol.toLowerCase() == 'rovs')) {
        _load();
        return;
      }
      final stored = ref.read(settingsProvider).data;
      final settings = _isRovs ? stored.forRovs() : stored;
      setState(() {
        _selectedConfig = cfg;
        _loadDnsProfile(settings, cfg);
        // These fields describe the selected profile, not the profile that
        // happened to be selected when SettingsPage was first constructed.
        _peerCtl.text = cfg?.peer ?? settings.peer;
        _passwordCtl.text = cfg?.password ?? settings.password;
        _totsMtuCtl.text = (_totsConfigMtu ?? settings.totsMtu).toString();
        // Preserve an unsaved manual hash edit; otherwise resolve the current
        // profile's hashes with the global settings fallback.
        if (!_hashesDirty) {
          _vkHashesCtl.text = settings.vkHashes.isNotEmpty
              ? settings.vkHashes
              : (cfg?.hashes ?? '');
        }
      });
    });
  }

  void _markHashesDirty() {
    _hashesDirty = true;
    _markDirty();
  }

  void _markDirty() {
    if (!mounted) return;
    Toast.show(
      context,
      'Сохраните настройки!',
      isError: true,
      duration: const Duration(seconds: 2),
    );
  }

  Future<void> _save() async {
    if (_busy || _loading) return;
    final api = ref.read(apiClientProvider);
    final baseUrl = api.baseUrl;

    // Commit the active IME edit before normalizing controllers or building
    // the payload. On Android the keyboard can keep a composing value alive
    // while the user scrolls to this button without pressing its checkmark.
    FocusManager.instance.primaryFocus?.unfocus();
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _loading || api.baseUrl != baseUrl) return;

    final workersText = _workersCtl.text.trim();
    final autoApiWorkersText = _autoApiWorkersCtl.text.trim();

    var w = int.tryParse(workersText) ?? kDefaultWorkers;
    if (w < kMinWorkers) w = kMinWorkers;
    if (w > kMaxWorkers) w = kMaxWorkers;
    if (_isRovs) w = w.clamp(5, 100).toInt();

    var aw = int.tryParse(autoApiWorkersText) ?? kDefaultAutoApiWorkers;
    if (aw < kMinAutoApiWorkers) aw = kMinAutoApiWorkers;
    if (aw > kMaxAutoApiWorkers) aw = kMaxAutoApiWorkers;

    if (_workersCtl.text != w.toString()) _workersCtl.text = w.toString();
    if (_autoApiWorkersCtl.text != aw.toString()) {
      _autoApiWorkersCtl.text = aw.toString();
    }

    // ВАЖНО: vkHashes всегда из контроллера — не подменяем на конфиг.
    // Это позволяет пользователю ввести хеши вручную и сохранить их
    // в settings.vkHashes. Backend fallback'ом возьмёт их, если у конфига
    // hashes пустые.
    final edited = _s.copyWith(
      peer: _peerCtl.text.trim(),
      vkHashes: _vkHashesCtl.text.trim(),
      password: _passwordCtl.text,
      workers: w,
      autoApiWorkers: aw,
      clientIds: _clientIdsCtl.text.trim(),
      deviceId: _deviceIdCtl.text.trim(),
      authMode: _authMode,
      externalHashesUrl: _externalHashesUrlCtl.text.trim(),
      enableSmartTunnel: _enableSmartTunnel,
      showCoreLogs: _showCoreLogs,
      shareVpn: _shareVpn,
      desktopSocks5Mode: _desktopSocks5Mode,
      previewUpdates: _previewUpdates,
      ipRoutingMode: _ipRoutingMode,
      ipRoutingIps: _ipRoutingIpsCtl.text.trim(),
      iosRoutingDomains: _iosRoutingDomainsCtl.text.trim(),
      androidAppRoutingMode: _androidAppRoutingMode,
      androidVpnApps: _isDesktop
          ? _parseDesktopApps(_desktopAppsCtl.text)
          : (_androidVpnApps.toList()..sort()),
      totsWorkers: (int.tryParse(_totsWorkersCtl.text.trim()) ?? 1)
          .clamp(1, 256)
          .toInt(),
      totsMtu: _totsConfigMtu != null
          ? _s.totsMtu
          : (int.tryParse(_totsMtuCtl.text.trim()) ?? 1200)
                .clamp(576, 1400)
                .toInt(),
      totsVkCallLinks: _totsVkLinksCtl.text.trim(),
      totsJazzRoomName: _totsJazzRoomCtl.text.trim(),
      totsJazzData: _totsJazzDataCtl.text.trim(),
      totsYaDocsData: _totsYaDocsDataCtl.text.trim(),
      totsMailDocsData: _totsMailDocsDataCtl.text.trim(),
      totsCupsData: _totsCupsDataCtl.text.trim(),
      wdttWorkers: _normalizedWdttWorkers(),
      wdttLocalPort: (int.tryParse(_wdttLocalPortCtl.text.trim()) ?? 9000)
          .clamp(1024, 65535)
          .toInt(),
      wdttDeviceId: _wdttDeviceIdCtl.text.trim(),
      mrttWorkers: _normalizedMrttWorkers(),
      mrttDeviceId: _mrttDeviceIdCtl.text.trim(),
      mrttTurnHosts: _mrttTurnHostsCtl.text.trim(),
    );
    final stored = ref.read(settingsProvider).data;
    var s = _isJorey
        ? stored.copyWith(
            ipRoutingMode: _ipRoutingMode,
            ipRoutingIps: _ipRoutingIpsCtl.text.trim(),
            androidAppRoutingMode: _androidAppRoutingMode,
            androidVpnApps: _isDesktop
                ? _parseDesktopApps(_desktopAppsCtl.text)
                : (_androidVpnApps.toList()..sort()),
          )
        : _isRovs
        ? edited.storeRovsView(stored)
        : edited;

    final configId = _selectedConfig?.id;
    if (_dnsDirty && configId != null) {
      final currentConfigId = ref.read(configsProvider).selected?.id;
      if (currentConfigId != configId) return;
      final address = _dnsAddressCtl.text.trim();
      final error = validateDnsAddress(_dnsType, address);
      if (error != null ||
          !_supportsDns(stored) ||
          !stored.dnsSupportedTypes.contains(_dnsType)) {
        Toast.show(context, error ?? 'Этот тип DNS недоступен', isError: true);
        return;
      }
      final auto = <String, String>{};
      if (_dnsType == 'auto') {
        if (_disabledAutoDns.length == _autoDnsAddress.length) {
          Toast.show(
            context,
            'Включите хотя бы один DNS-сервер',
            isError: true,
          );
          return;
        }
        for (final option in _autoDnsAddress.entries) {
          if (_disabledAutoDns.contains(option.key)) {
            auto[option.key] = '';
          } else {
            final value = option.value.text.trim();
            if (value.isEmpty) continue;
            final problem = validateDnsAddress(option.key, value);
            if (problem != null) {
              Toast.show(
                context,
                '${dnsTypeNames[option.key]}: $problem',
                isError: true,
              );
              return;
            }
            auto[option.key] = value;
          }
        }
      }
      s = s.copyWith(
        dnsProfiles: {
          ...stored.dnsProfiles,
          configId.toString(): {
            'dns_type': _dnsType,
            'dns_address': address,
            if (auto.isNotEmpty) 'dns_auto': auto,
          },
        },
      );
    }

    setState(() => _busy = true);
    var ok = false;
    try {
      ok = await ref.read(settingsProvider.notifier).save(s);
    } catch (_) {
      // Keep the button usable even if a provider or transport throws.
    }
    if (!mounted) return;
    if (api.baseUrl != baseUrl) {
      setState(() => _busy = false);
      return;
    }
    setState(() {
      _busy = false;
      _s = _isRovs ? s.forRovs() : s;
      if (ok) {
        _hashesDirty = false;
        if (_selectedConfig?.id == configId) _dnsDirty = false;
      }
    });
    final saveError = ref.read(settingsProvider).error;
    Toast.show(
      context,
      ok
          ? 'Настройки сохранены'
          : (saveError == null || saveError.trim().isEmpty
                ? 'Ошибка сохранения настроек'
                : 'Ошибка сохранения: $saveError'),
      isError: !ok,
      duration: ok ? const Duration(seconds: 3) : const Duration(seconds: 7),
    );
  }

  void _setAuthMode(String mode, VkTokenState vk) {
    if (mode == 'autoApi' || mode == 'autoVk') {
      if (!vk.hasToken) {
        Toast.show(
          context,
          _isIos
              ? 'Требуется авторизация Мессенджера Паши'
              : 'Требуется авторизация ВК',
          isError: true,
        );
        return;
      }
    }
    setState(() => _authMode = mode);
    _markDirty();
  }

  Future<void> _onLoginTap() async {
    final vk = ref.read(vkProvider);
    if (vk.hasToken) {
      Toast.show(
        context,
        _isIos ? 'Токен Мессенджера Паши уже активен' : 'Токен ВК уже активен',
      );
      return;
    }
    // Окно открывается сразу и само запускает вход. На новой машине вход
    // начинается со скачивания браузера (~120 МиБ), поэтому молчаливое
    // ожидание выглядело как «нажал — ничего не произошло».
    final ok = await showVkLoginDialog(context);
    if (!mounted) return;
    if (ok)
      Toast.show(
        context,
        _isIos ? 'Вход в Мессенджер Пашки выполнен' : 'Вход в ВК выполнен',
      );
  }

  Future<void> _onOpenWrtTap() async {
    final action = await showOpenWrtActionDialog(context);
    if (action == null || !mounted) return;
    if (action == 'install') {
      await showOpenWrtInstallFlow(context);
      return;
    }
    if (action == 'connect') {
      await _onConnectRouter();
    }
  }

  Future<void> _onConnectRouter() async {
    final chosen = await showRouterModal(context);
    if (chosen == null || !mounted) return;
    final ok = await showConfirmDialog(
      context,
      title: 'Установить соединение?',
      message:
          'Все API-запросы будут переключены на ${chosen.displayName} '
          '(${chosen.ip}:1062).',
      confirmLabel: 'Подключить',
    );
    if (ok != true || !mounted) return;
    final success = await ref.read(routerProvider.notifier).connect(chosen);
    if (!mounted) return;
    if (success) {
      Toast.show(context, 'Подключено к роутеру ${chosen.displayName}');
    } else {
      final err = ref.read(routerProvider).error ?? 'Ошибка подключения';
      Toast.show(context, err, isError: true);
    }
  }

  Future<void> _onDisconnectRouter() async {
    final ok = await showConfirmDialog(
      context,
      title: 'Отключиться от роутера?',
      message: 'API вернётся на 127.0.0.1.',
      confirmLabel: 'Отключить',
    );
    if (ok != true || !mounted) return;
    await ref.read(routerProvider.notifier).disconnect();
  }

  Future<void> _onRemoveRouter(RouterInfo r) async {
    final ok = await showConfirmDialog(
      context,
      title: 'Удалить роутер?',
      message: '${r.displayName} (${r.ip}) будет удалён.',
      confirmLabel: 'Удалить',
    );
    if (ok != true || !mounted) return;
    await ref.read(routerProvider.notifier).removeRouter(r.ip);
  }

  @override
  Widget build(BuildContext context) {
    // SettingsPage is kept alive inside the desktop/mobile PageView. Listen to
    // profile changes so switching configs on the Connection page immediately
    // updates protocol-specific settings without restarting the app.
    ref.listen<ConfigsState>(configsProvider, (previous, next) {
      if (previous?.selectedId != next.selectedId) {
        _syncSelectedConfigAfterFrame();
      }
    });
    ref.listen<RouterState>(routerProvider, (previous, next) {
      if (previous?.activeRouter?.ip == next.activeRouter?.ip) return;
      setState(() => _loading = true);
      // The API base-URL subscriptions also reload; start after those events
      // so this page waits for the current router's own settings and configs.
      unawaited(Future.microtask(_load));
    });
    if (_loading) return const Center(child: CircularProgressIndicator());

    final vk = ref.watch(vkProvider);
    final routerState = ref.watch(routerProvider);
    final isOpenWrt =
        routerState.activeRouter?.platform.toLowerCase() == 'openwrt';

    final hasConfig = ref.watch(
      configsProvider.select((state) => state.selected != null),
    );
    final items = <WidgetBuilder>[
      (_) => SegmentedButton<bool>(
        segments: const [
          ButtonSegment(value: false, label: Text('Основные')),
          ButtonSegment(value: true, label: Text('Панель')),
        ],
        selected: {_panelTab},
        onSelectionChanged: (selection) =>
            setState(() => _panelTab = selection.single),
      ),
      (_) => const SizedBox(height: 18),
      if (_panelTab)
        (_) => Consumer(
          builder: (context, ref, _) {
            final job = ref.watch(serverInstallJobProvider);
            if (supportsSavedServers) ref.watch(savedServersProvider);
            return GlassCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  FilledButton.icon(
                    onPressed: job.running
                        ? null
                        : () => chooseServerForInstall(
                            context,
                            SshServerProtocol.panel,
                            ref: ref,
                          ),
                    icon: const Icon(Icons.dashboard_outlined),
                    label: const Text('Установить LaLune Panel'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: job.running
                        ? null
                        : () => showServerInstallDialog(context),
                    icon: const Icon(Icons.dns_outlined),
                    label: const Text('Установить на сервер'),
                  ),
                  if (job.status.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text('${job.percent}% · ${job.status}'),
                  ],
                  if (job.running)
                    LinearProgressIndicator(value: job.percent / 100),
                  if (supportsSavedServers)
                    TextButton.icon(
                      onPressed: () => showSavedServers(context),
                      icon: const Icon(Icons.storage_outlined),
                      label: const Text('Сохранённые серверы'),
                    ),
                  if (job.result case final result?)
                    ServerInstallResultDetails(result: result),
                  if (job.error case final error?) Text(error),
                ],
              ),
            );
          },
        ),
      if (!_panelTab && !hasConfig) ...[
        if (_isIos) ...[
          (_) => _buildBindingManagerButton(),
          (_) => const SizedBox(height: 18),
        ] else ...[
          (_) => GlassCard(child: _buildBindingActionsBar()),
          (_) => const SizedBox(height: 18),
          (_) => _sectionTitle('Аккаунт ВКонтакте'),
          (_) => GlassCard(
            child: vk.hasToken
                ? _buildTokenActiveBadge()
                : _buildLoginButton(vk),
          ),
          (_) => const SizedBox(height: 18),
        ],
        (_) => _sectionTitle('Аккаунт ВБ Чата'),
        (_) => GlassCard(child: WbChatSessionActions(forRouter: isOpenWrt)),
      ] else if (!_panelTab) ...[
        if (_isIos) ...[
          (_) => _buildBindingManagerButton(),
          (_) => const SizedBox(height: 18),
        ] else ...[
          (_) => GlassCard(child: _buildBindingActionsBar()),
          (_) => const SizedBox(height: 18),
        ],
        (_) => _sectionTitle('Основные настройки'),
        (_) => GlassCard(child: _buildMainBlock(isOpenWrt: isOpenWrt)),
        (_) => const SizedBox(height: 18),
        // MRTT берёт привязку сервера из ссылки mrtt://, поэтому режимы
        // авторизации CSQTT (хеши/АвтоAPI/АвтоВК) к нему не применяются.
        if (!_isTots && !_isMrtt && !_isJorey) ...[
          (_) => _sectionTitle('Авторизация'),
          (_) => _buildAuthBlock(vk),
          (_) => const SizedBox(height: 18),
        ],
        if (!_isTots &&
            !_isJorey &&
            defaultTargetPlatform == TargetPlatform.iOS) ...[
          (_) => _sectionTitle('ВБ Чат для ToTS'),
          (_) => const GlassCard(child: WbChatSessionActions()),
          (_) => const SizedBox(height: 18),
        ],
        (_) => _sectionTitle('Маршрутизация VPN'),
        (_) => GlassCard(child: _buildRoutingBlock(isOpenWrt: isOpenWrt)),
        if (_supportsDns(_s))
          (_) => GlassCard(child: _buildDnsBlock(_s.dnsSupportedTypes)),
        (_) => const SizedBox(height: 18),
        if (!_isJorey) ...[
          (_) => _sectionTitle(
            _isTots
                ? 'Настройки ToTS'
                : (_isWdtt
                      ? 'Настройки WDTToR'
                      : (_isMrtt ? 'Настройки MRTT' : 'Продвинутые настройки')),
          ),
          (_) => _isTots
              ? GlassCard(child: _buildTotsBlock(vk, forRouter: isOpenWrt))
              : (_isWdtt
                    ? GlassCard(child: _buildWdttBlock(vk))
                    : (_isMrtt
                          ? GlassCard(
                              child: _buildMrttBlock(forRouter: isOpenWrt),
                            )
                          : GlassCard(child: _buildCsqttAdvancedBlock()))),
          (_) => const SizedBox(height: 18),
        ],
        if (_isAndroid && routerState.activeRouter == null) ...[
          (_) => _sectionTitle('Продвинутые настройки Android'),
          (_) => GlassCard(child: _buildAndroidAdvancedBlock()),
          (_) => const SizedBox(height: 18),
        ],
        if (!_isJorey) ...[
          (_) => _sectionTitle('Экспериментальное'),
          (_) => GlassCard(
            child: _buildExperimentalBlock(routerState: routerState),
          ),
          (_) => const SizedBox(height: 22),
        ],
        (_) => ElevatedButton(
          onPressed: _busy ? null : _save,
          child: Text(_busy ? 'Сохранение...' : 'Сохранить настройки'),
        ),
      ],
    ];

    // The settings cards do not overlap, so Flutter can reuse the same
    // backdrop blur without changing the glass effect on individual cards.
    return BackdropGroup(
      child: ListView.builder(
        key: PageStorageKey(
          _panelTab
              ? 'server-panel'
              : hasConfig
              ? 'settings-page'
              : 'account-settings',
        ),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
        itemCount: items.length,
        itemBuilder: (context, index) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: SizedBox(
              width: double.infinity,
              child: items[index](context),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBindingManagerButton() {
    return BindingManagerButton(
      onTap: () => showBindingManagerDialog(context, ref),
    );
  }

  /// Прежняя панель импорта/экспорта привязок для Android и десктопа.
  Widget _buildBindingActionsBar() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'ПРИВЯЗКИ АККАУНТОВ',
          style: TextStyle(
            fontSize: 10.5,
            letterSpacing: 0.7,
            fontWeight: FontWeight.w700,
            color: Colors.white.withOpacity(0.4),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => showBindingImportDialog(context),
                icon: const Icon(Icons.login, size: 16),
                label: const Text('Импортировать привязки'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  side: BorderSide(color: Colors.white.withOpacity(0.2)),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => showBindingExportDialog(context, ref),
                icon: const Icon(Icons.save_alt, size: 16),
                label: const Text('Экспорт привязок'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  side: BorderSide(color: Colors.white.withOpacity(0.2)),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// Один вход для VK и MAX на iOS: вместо отдельных кнопок входа в каждом
  /// протоколе открывается окно «Управление привязками».
  Widget _buildVkAuthAction(VkTokenState vk) {
    if (_isIos) return _buildBindingManagerButton();
    return vk.hasToken ? _buildTokenActiveBadge() : _buildLoginButton(vk);
  }

  Widget _buildMainBlock({required bool isOpenWrt}) {
    final cfg = _selectedConfig;
    final automaticWorkers = isOpenWrt && _s.autoWorkers;
    // Peer/password/CSQTT workers belong to the CSQTT link. MRTT keeps them
    // inside its own settings block (own workers, no peer/password).
    final showCsqttCore = !_isTots && !_isMrtt && !_isJorey;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (cfg != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                const Icon(Icons.link, size: 14, color: Color(0xFF7CFF9A)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Конфиг: ${cfg.displayName} · ${cfg.protocol}',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: Colors.white.withOpacity(0.75),
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              'Конфиг не выбран. Выберите во вкладке «Подключение».',
              style: TextStyle(
                fontSize: 12,
                color: Colors.white.withOpacity(0.55),
              ),
            ),
          ),

        if (_isJorey) ...[
          Text('Сервер WSS: ${cfg?.peer ?? ''}'),
          const SizedBox(height: 6),
          const Text(
            'Параметры TLS и ключ доступа загружаются из профиля Jorey.',
          ),
        ],
        if (showCsqttCore) ...[
          InputRow(label: 'Peer', controller: _peerCtl, readOnly: true),
          InputRow(
            label: 'Password',
            controller: _passwordCtl,
            readOnly: true,
            obscureText: true,
          ),
        ],

        if (showCsqttCore)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 130,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      'Workers',
                      style: TextStyle(color: Colors.white.withOpacity(0.7)),
                    ),
                  ),
                ),
                Expanded(
                  child: Builder(
                    builder: (context) {
                      final value = int.tryParse(_workersCtl.text.trim());
                      return TextField(
                        controller: _workersCtl,
                        enabled: !automaticWorkers,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(fontSize: 13.5),
                        decoration: InputDecoration(
                          hintText: '$kDefaultWorkers',
                          helperText: automaticWorkers
                              ? 'Роутер подберёт число воркеров по доступной памяти при подключении.'
                              : 'Рекомендуется $kDefaultWorkers · допустимо от '
                                    '$kMinWorkers до $kMaxWorkers. После сохранения '
                                    'переподключитесь; фактическое число согласуется с сервером.',
                          helperMaxLines: 8,
                          helperStyle: const TextStyle(fontSize: 10.5),
                          suffixIcon:
                              automaticWorkers || value == kDefaultWorkers
                              ? null
                              : IconButton(
                                  tooltip: 'Сбросить на $kDefaultWorkers',
                                  icon: const Icon(Icons.restart_alt, size: 18),
                                  onPressed: () {
                                    setState(
                                      () =>
                                          _workersCtl.text = '$kDefaultWorkers',
                                    );
                                    _markDirty();
                                  },
                                ),
                        ),
                        onChanged: (_) {
                          setState(() {});
                          _markDirty();
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        if (showCsqttCore && isOpenWrt)
          _toggleRow('Авто воркеры', _s.autoWorkers, (v) {
            setState(() => _s = _s.copyWith(autoWorkers: v));
            _markDirty();
          }),
      ],
    );
  }

  Future<void> _loadInstalledApps() async {
    if (!_isAndroid || _loadingApps) return;
    setState(() => _loadingApps = true);
    try {
      final result = await ref
          .read(apiClientProvider)
          .getJsonList('/apps/installed');
      if (!mounted) return;
      setState(() {
        _installedApps =
            result
                .whereType<Map>()
                .map((item) => Map<String, dynamic>.from(item))
                .where(
                  (item) => (item['packageName'] ?? '').toString().isNotEmpty,
                )
                .toList()
              ..sort(
                (a, b) => (a['label'] ?? a['packageName'])
                    .toString()
                    .toLowerCase()
                    .compareTo(
                      (b['label'] ?? b['packageName']).toString().toLowerCase(),
                    ),
              );
      });
    } catch (_) {
      if (mounted)
        Toast.show(
          context,
          'Не удалось получить список приложений Android',
          isError: true,
        );
    } finally {
      if (mounted) setState(() => _loadingApps = false);
    }
  }

  Future<void> _chooseAndroidApps() async {
    if (_installedApps.isEmpty) {
      await _loadInstalledApps();
      if (_installedApps.isEmpty || !mounted) return;
    }
    final result = await showPointDialog<Set<String>>(
      context: context,
      barrierColor: Colors.black.withOpacity(0.45),
      builder: (_) => _AndroidAppsPickerDialog(
        installedApps: _installedApps,
        initialSelected: _androidVpnApps,
      ),
    );
    if (result != null && mounted) {
      setState(() => _androidVpnApps = result);
      _markDirty();
    }
  }

  List<String> _parseDesktopApps(String text) {
    final result = <String>[];
    final seen = <String>{};
    for (final part in text.split(RegExp(r'[\n,;]+'))) {
      final value = part.trim();
      if (value.isEmpty) continue;
      final key = value.toLowerCase();
      if (seen.add(key)) result.add(value);
    }
    return result..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  }

  List<String> _parseRuleLines(String text) {
    final result = <String>[];
    final seen = <String>{};
    for (final part in text.split(RegExp(r'[\n,]+'))) {
      final value = part.trim();
      if (value.isEmpty) continue;
      if (seen.add(value)) result.add(value);
    }
    return result;
  }

  Future<Map<String, String>> _androidLabels() async {
    if (_installedApps.isEmpty) await _loadInstalledApps();
    final labels = <String, String>{};
    for (final item in _installedApps) {
      final package = (item['packageName'] ?? '').toString().trim();
      if (package.isEmpty) continue;
      labels[package] = (item['label'] ?? package).toString();
    }
    return labels;
  }

  Future<List<String>> _appsForExport() async {
    if (_isAndroid) {
      final labels = await _androidLabels();
      final names = _androidVpnApps.map((p) => labels[p] ?? p).toSet().toList()
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      return names;
    }
    if (_isDesktop) return _parseDesktopApps(_desktopAppsCtl.text);
    return const [];
  }

  Future<void> _importRoutingRules() async {
    if (_rulesBusy) return;
    setState(() => _rulesBusy = true);
    try {
      final picked = await FilePicker.platform.pickFiles(
        withData: true,
        type: FileType.any,
      );
      if (picked == null || picked.files.isEmpty) return;
      final pickedFile = picked.files.single;
      if (pickedFile.size > 1024 * 1024) {
        if (mounted) Toast.show(context, 'Файл слишком большой', isError: true);
        return;
      }
      Uint8List? bytes = pickedFile.bytes;
      final path = pickedFile.path;
      if (bytes == null && path != null && path.isNotEmpty) {
        bytes = await File(path).readAsBytes();
      }
      if (bytes == null) {
        if (mounted) Toast.show(context, 'Не удалось прочитать файл', isError: true);
        return;
      }
      final data = RoutingRulesCodec.decode(utf8.decode(bytes));

      var skippedApps = 0;
      var apps = data.apps;
      if (apps != null) {
        if (_isAndroid) {
          final labels = await _androidLabels();
          final byLabel = <String, String>{};
          labels.forEach((package, label) {
            byLabel.putIfAbsent(label.trim().toLowerCase(), () => package);
          });
          final resolved = <String>[];
          for (final raw in apps!) {
            final name = raw.trim();
            if (name.isEmpty) continue;
            if (labels.containsKey(name)) {
              resolved.add(name);
              continue;
            }
            final package = byLabel[name.toLowerCase()];
            if (package != null) {
              resolved.add(package);
            } else {
              skippedApps++;
            }
          }
          apps = resolved.toSet().toList()
            ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
        } else if (!_isDesktop) {
          apps = null; // iOS and routers do not route per application.
        }
      }

      if (!mounted) return;
      setState(() {
        if (data.ipMode != null) _ipRoutingMode = data.ipMode!;
        if (data.ips != null) _ipRoutingIpsCtl.text = data.ips!.join('\n');
        if (data.domains != null) {
          _iosRoutingDomainsCtl.text = data.domains!.join('\n');
        }
        if (apps != null && (_isAndroid || _isDesktop)) {
          if (data.appMode != null) _androidAppRoutingMode = data.appMode!;
          _androidVpnApps = apps!.toSet();
          if (_isDesktop) _desktopAppsCtl.text = apps!.join('\n');
        }
      });
      await _save();
      if (skippedApps > 0 && mounted) {
        Toast.show(
          context,
          'Не найдено приложений: $skippedApps',
          isError: true,
          duration: const Duration(seconds: 4),
        );
      }
    } on FormatException catch (error) {
      if (mounted) Toast.show(context, error.message, isError: true);
    } catch (_) {
      if (mounted) {
        Toast.show(context, 'Не удалось импортировать правила', isError: true);
      }
    } finally {
      if (mounted) setState(() => _rulesBusy = false);
    }
  }

  Future<void> _exportRoutingRules() async {
    if (_rulesBusy) return;
    setState(() => _rulesBusy = true);
    try {
      final content = RoutingRulesCodec.encode(
        ipMode: _ipRoutingMode,
        ips: _parseRuleLines(_ipRoutingIpsCtl.text),
        domains: _parseRuleLines(_iosRoutingDomainsCtl.text),
        appMode: _androidAppRoutingMode,
        appNames: await _appsForExport(),
        includeApps: _isAndroid || _isDesktop,
      );
      final now = DateTime.now();
      String two(int value) => value.toString().padLeft(2, '0');
      final fileName =
          'lalune-rules-${now.year}${two(now.month)}${two(now.day)}_'
          '${two(now.hour)}${two(now.minute)}${two(now.second)}.lalune-rules';
      final writeLocally = Platform.isLinux || Platform.isMacOS;
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Сохранить правила LaLune',
        fileName: fileName,
        bytes: writeLocally ? null : Uint8List.fromList(utf8.encode(content)),
        lockParentWindow: true,
      );
      if (path == null) return;
      if (writeLocally) await File(path).writeAsString(content, flush: true);
      if (mounted) Toast.show(context, 'Правила сохранены');
    } catch (_) {
      if (mounted) {
        Toast.show(context, 'Не удалось сохранить правила', isError: true);
      }
    } finally {
      if (mounted) setState(() => _rulesBusy = false);
    }
  }

  Widget _buildRoutingRulesActions() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 16),
        const Divider(height: 1),
        const SizedBox(height: 12),
        Text(
          'Правила маршрутизации (.lalune-rules)',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: Colors.white.withOpacity(0.9),
          ),
        ),
        const SizedBox(height: 5),
        Text(
          'Импорт заменяет текущие IP-, доменные и прикладные правила. На iOS правила для приложений игнорируются.',
          style: TextStyle(
            fontSize: 11.5,
            height: 1.45,
            color: Colors.white.withOpacity(0.55),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: _rulesBusy ? null : _importRoutingRules,
              icon: const Icon(Icons.file_open, size: 17),
              label: const Text('Импорт'),
            ),
            OutlinedButton.icon(
              onPressed: _rulesBusy ? null : _exportRoutingRules,
              icon: const Icon(Icons.save_alt, size: 17),
              label: const Text('Экспорт'),
            ),
          ],
        ),
        const SizedBox(height: 4),
      ],
    );
  }

  Widget _buildRoutingBlock({required bool isOpenWrt}) {
    final isIos = !isOpenWrt && defaultTargetPlatform == TargetPlatform.iOS;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'IP-адреса',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: Colors.white.withOpacity(0.9),
          ),
        ),
        const SizedBox(height: 5),
        Text(
          isIos
              ? 'Применяется при переподключении. Поддерживаются IPv4 и CIDR. IPv6 не передаётся через текущий TUN.'
              : 'Настройка общая для поддерживаемых протоколов. Можно указывать IPv4, IPv6 и CIDR — по одному на строку.',
          style: TextStyle(
            fontSize: 11.5,
            height: 1.45,
            color: Colors.white.withOpacity(0.55),
          ),
        ),
        const SizedBox(height: 10),
        _rowDropdown(
          isIos ? 'Режим маршрутизации' : 'Режим IP',
          _ipRoutingMode == 'whitelist' ? 'Белый список' : 'Чёрный список',
          _isDesktop
              ? const ['Чёрный список']
              : const ['Чёрный список', 'Белый список'],
          (v) {
            setState(
              () => _ipRoutingMode = v == 'Белый список'
                  ? 'whitelist'
                  : 'blacklist',
            );
            _markDirty();
          },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: TextField(
            controller: _ipRoutingIpsCtl,
            minLines: 3,
            maxLines: 6,
            keyboardType: TextInputType.multiline,
            style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
            decoration: InputDecoration(
              labelText: 'IP / CIDR',
              hintText: isIos
                  ? '203.0.113.8\n198.51.100.0/24'
                  : '192.168.1.10\n10.0.0.0/8\n2001:db8::/32',
              helperText: isIos
                  ? (_ipRoutingMode == 'whitelist'
                        ? 'Указанные IPv4-подсети идут через VPN.'
                        : 'Указанные IPv4-подсети идут напрямую.')
                  : _ipRoutingMode == 'whitelist'
                  ? 'Белый список: только эти IP идут через VPN.'
                  : (_isDesktop
                        ? 'Чёрный список: эти IP идут напрямую, остальные — через VPN. На Windows/Linux применяются IPv4 и IPv4/CIDR; IPv6 у текущего desktop TUN и так не перехватывается.'
                        : 'Чёрный список: эти IP должны идти напрямую, остальные — через VPN. Исключение IP поддерживается на Android 13+.'),
              helperMaxLines: 3,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            onChanged: (_) => _markDirty(),
          ),
        ),
        if (isIos && !_isTots && !_isJorey && !_isMrtt && !_isWdtt)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: TextField(
              controller: _iosRoutingDomainsCtl,
              minLines: 2,
              maxLines: 6,
              keyboardType: TextInputType.multiline,
              autocorrect: false,
              style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
              decoration: const InputDecoration(
                labelText: 'Домены',
                hintText: 'example.org',
                helperText:
                    'По одному на строку. Применяется при переподключении. '
                    'Недоступно, если приложение скрывает имя сайта от VPN.',
                helperMaxLines: 3,
              ),
              onChanged: (_) => _markDirty(),
            ),
          ),
        _buildRoutingRulesActions(),
        if (_isDesktop) ...[
          const SizedBox(height: 16),
          const Divider(height: 1),
          const SizedBox(height: 12),
          Text(
            'Приложения ПК',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Colors.white.withOpacity(0.9),
            ),
          ),
          const SizedBox(height: 5),
          Text(
            'Имена процессов или окон (или PID), по одному на строку. Применяется при следующем подключении VPN.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.45,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
          const SizedBox(height: 8),
          _rowDropdown(
            'Режим приложений',
            _androidAppRoutingMode == 'whitelist'
                ? 'Белый список'
                : 'Чёрный список',
            const ['Чёрный список', 'Белый список'],
            (v) {
              setState(
                () => _androidAppRoutingMode = v == 'Белый список'
                    ? 'whitelist'
                    : 'blacklist',
              );
              _markDirty();
            },
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _desktopAppsCtl,
            minLines: 2,
            maxLines: 5,
            autocorrect: false,
            style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
            decoration: const InputDecoration(
              labelText: 'Процессы / окна',
              hintText: 'Steam\nsteamwebhelper.exe\n1234',
            ),
            onChanged: (_) => _markDirty(),
          ),
        ],
        if (_isAndroid) ...[
          const SizedBox(height: 16),
          const Divider(height: 1),
          const SizedBox(height: 12),
          Text(
            'Приложения Android',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Colors.white.withOpacity(0.9),
            ),
          ),
          const SizedBox(height: 5),
          Text(
            'Выберите приложения по установленному пакету. Изменения применятся при следующем подключении VPN.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.45,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
          const SizedBox(height: 8),
          _rowDropdown(
            'Режим приложений',
            _androidAppRoutingMode == 'whitelist'
                ? 'Белый список'
                : 'Чёрный список',
            const ['Чёрный список', 'Белый список'],
            (v) {
              setState(
                () => _androidAppRoutingMode = v == 'Белый список'
                    ? 'whitelist'
                    : 'blacklist',
              );
              _markDirty();
            },
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _loadingApps ? null : _chooseAndroidApps,
              icon: _loadingApps
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.apps, size: 17),
              label: Text(
                _loadingApps
                    ? 'Загрузка приложений...'
                    : 'Выбрать приложения (' +
                          _androidVpnApps.length.toString() +
                          ')',
              ),
            ),
          ),
          Text(
            _androidAppRoutingMode == 'whitelist'
                ? 'Белый список: через VPN идут только выбранные приложения.'
                : 'Чёрный список: выбранные приложения идут напрямую, остальные — через VPN.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.45,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
        ],
      ],
    );
  }

  Map<String, dynamic> _decodeTotsConfig() {
    final raw = _selectedConfig?.rawLink.trim() ?? '';
    if (!raw.toLowerCase().startsWith('tots://')) return const {};
    try {
      final payload = base64Url.normalize(raw.substring(7).trim());
      final decoded = jsonDecode(utf8.decode(base64Url.decode(payload)));
      return decoded is Map<String, dynamic> ? decoded : const {};
    } catch (_) {
      return const {};
    }
  }

  int? get _totsConfigMtu {
    final mtu = _decodeTotsConfig()['mtu'];
    return mtu is num && mtu >= 576 && mtu <= 1400 ? mtu.toInt() : null;
  }

  Map<String, dynamic> _decodedTotsProviderData() {
    final decoded = _decodeTotsConfig();
    if (decoded.isEmpty) return const {};
    final data = decoded['provider_data'];
    final fields = data is Map<String, dynamic> ? data : <String, dynamic>{};
    const providerKeys = {
      'vk',
      'jazz',
      'ya-docs',
      'mail-docs',
      'cups',
      'telemost',
      'wb-chat',
      'max',
      'vk-workspace',
      'mine-turns',
    };
    final primary = (decoded['provider'] ?? 'vk').toString();
    const workspace = {'vk-workspace', 'workspace', 'vk-teams', 'myteam'};
    final normalized = fields.keys.any(providerKeys.contains)
        ? fields
        : {primary: fields};
    return {
      ...normalized,
      // Workspace needs no fields, but only offer it if the profile names it.
      if (workspace.contains(primary)) 'vk-workspace': <String, dynamic>{},
    };
  }

  bool _totsHasData(String provider) {
    if (_decodedTotsProviderData().containsKey(provider)) return true;
    switch (provider) {
      case 'vk':
        return _s.totsVkAuthMode == 'autoApi' ||
            _totsVkLinksCtl.text.trim().isNotEmpty ||
            (_isIos && ref.read(vkProvider).hasToken);
      case 'jazz':
        return _totsJazzDataCtl.text.trim().isNotEmpty;
      case 'ya-docs':
        return _totsYaDocsDataCtl.text.trim().isNotEmpty;
      case 'mail-docs':
        return _totsMailDocsDataCtl.text.trim().isNotEmpty;
      case 'cups':
        return _totsCupsDataCtl.text.trim().isNotEmpty;
      // MAX хранит не текст, а привязку аккаунта и группы.
      case 'max':
        return maxBinding.bound;
    }
    return false;
  }

  void _missingTotsProviderData(String provider) {
    final message = provider == 'vk-workspace'
        ? _isIos
              ? 'Workspace Паши не предусмотрен в этом профиле ToTS'
              : 'VK Workspace не предусмотрен в этом профиле ToTS'
        : 'Для $provider не указаны provider data';
    Toast.show(context, message, isError: true);
  }

  void _setTotsProviderEnabled(String provider, bool value) {
    if (value && !_totsHasData(provider)) {
      _missingTotsProviderData(provider);
      return;
    }
    setState(() {
      switch (provider) {
        case 'vk-workspace':
          _s = _s.copyWith(totsVkWorkspaceEnabled: value);
          break;
        case 'vk':
          _s = _s.copyWith(totsVkEnabled: value);
          break;
        case 'jazz':
          _s = _s.copyWith(totsJazzEnabled: value);
          break;
        case 'ya-docs':
          _s = _s.copyWith(totsYaDocsEnabled: value);
          break;
        case 'mail-docs':
          _s = _s.copyWith(totsMailDocsEnabled: value);
          break;
        case 'cups':
          _s = _s.copyWith(totsCupsEnabled: value);
          break;
        case 'wb-chat':
          _s = _s.copyWith(totsWbChatEnabled: value);
          break;
        case 'max':
          _s = _s.copyWith(totsMaxEnabled: value);
          break;
      }
    });
    _markDirty();
  }

  Widget _totsPercentRow(
    String provider,
    int value,
    bool enabled,
    TextEditingController controller,
    ValueChanged<int> onChanged,
  ) {
    final available = _totsHasData(provider);
    final active = available && enabled;
    void apply(int next) {
      final v = next.clamp(0, 100).toInt();
      controller.text = v.toString();
      onChanged(v);
      _markDirty();
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: active ? null : () => _missingTotsProviderData(provider),
              child: AbsorbPointer(
                absorbing: !active,
                child: Slider(
                  min: 0,
                  max: 100,
                  divisions: 100,
                  value: value.clamp(0, 100).toDouble(),
                  onChanged: (v) => apply(v.round()),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 84,
            child: TextField(
              controller: controller,
              readOnly: !active,
              onTap: active ? null : () => _missingTotsProviderData(provider),
              keyboardType: TextInputType.number,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14),
              decoration: const InputDecoration(
                isDense: true,
                suffixText: '%',
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 12,
                ),
              ),
              onChanged: (raw) {
                final parsed = int.tryParse(raw);
                if (parsed != null) onChanged(parsed.clamp(0, 100).toInt());
                _markDirty();
              },
              onEditingComplete: () {
                apply(
                  (int.tryParse(controller.text) ?? value)
                      .clamp(0, 100)
                      .toInt(),
                );
                FocusScope.of(context).unfocus();
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _totsProviderFrame({
    required String provider,
    required String title,
    required bool enabled,
    required int percent,
    required TextEditingController percentController,
    required ValueChanged<int> onPercent,
    Widget? info,
    required List<Widget> children,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 14),
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (info != null) ...[const SizedBox(width: 4), info],
              const SizedBox(width: 4),
              Switch(
                value: enabled,
                onChanged: (v) => _setTotsProviderEnabled(provider, v),
              ),
            ],
          ),
          const _ProtocolSettingsLabel('Доля воркеров'),
          _totsPercentRow(
            provider,
            percent,
            enabled,
            percentController,
            onPercent,
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }

  String _totsProviderHint(String provider, String fallback) {
    final data = _decodedTotsProviderData()[provider];
    return data is Map && data.isNotEmpty
        ? const JsonEncoder.withIndent('  ').convert(data)
        : fallback;
  }

  Widget _totsJsonField(
    String label,
    TextEditingController controller,
    String hint,
  ) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: TextField(
        controller: controller,
        minLines: 2,
        maxLines: 5,
        style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          border: const OutlineInputBorder(),
        ),
        onChanged: (_) {
          setState(() {});
          _markDirty();
        },
      ),
    );
  }

  Widget _buildTotsBlock(VkTokenState vk, {required bool forRouter}) {
    final jazzInfo = IconButton(
      tooltip: 'Jazz',
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
      onPressed: () => Toast.show(
        context,
        'Jazz требует отдельную заранее созданную сервером комнату на каждый ToTS Worker, даже как fallback. Для N Worker создай новый tots:// конфиг через API с provider_data.jazz.worker_count=N. Нельзя просто менять worker_count в готовом конфиге.',
        duration: const Duration(seconds: 5),
      ),
      icon: const Icon(Icons.error_outline, size: 19, color: Color(0xFF63E68B)),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _ProtocolSettingsLabel('Подключение'),
        const SizedBox(height: 8),
        _fieldRow('Workers', _totsWorkersCtl),
        InputRow(
          label: 'MTU',
          controller: _totsMtuCtl,
          readOnly: _totsConfigMtu != null,
          onChanged: (_) => _markDirty(),
        ),
        _toggleRow('Relay only', _s.totsRelayOnly, (v) {
          setState(() => _s = _s.copyWith(totsRelayOnly: v));
          _markDirty();
        }),
        const SizedBox(height: 12),
        const _ProtocolSettingsLabel('Провайдеры'),
        const SizedBox(height: 6),
        Text(
          'Проценты автоматически нормализуются до 100 при запуске. Провайдер без provider data нельзя включить или изменить.',
          style: TextStyle(
            fontSize: 11.5,
            height: 1.4,
            color: Colors.white.withOpacity(0.55),
          ),
        ),
        const SizedBox(height: 10),
        _totsProviderFrame(
          provider: 'vk',
          title: _isIos ? 'Мессенджер Пашки' : 'VK',
          enabled: _s.totsVkEnabled && _totsHasData('vk'),
          percent: _s.totsVkPercent,
          percentController: _totsVkPercentCtl,
          onPercent: (v) => setState(() => _s = _s.copyWith(totsVkPercent: v)),
          children: [
            _rowDropdown(
              _isIos ? 'Режим Мессенджера Паши' : 'VK режим',
              _s.totsVkAuthMode == 'autoApi' ? 'АвтоAPI' : 'Ручные',
              const ['Ручные', 'АвтоAPI'],
              (v) {
                if (v == 'АвтоAPI' && !vk.hasToken) {
                  Toast.show(
                    context,
                    _isIos
                        ? 'Для АвтоAPI требуется авторизация Мессенджера Паши'
                        : 'Для АвтоAPI требуется авторизация ВК',
                    isError: true,
                  );
                  return;
                }
                setState(
                  () => _s = _s.copyWith(
                    totsVkAuthMode: v == 'АвтоAPI' ? 'autoApi' : 'manual',
                  ),
                );
                _markDirty();
              },
            ),
            if (_s.totsVkAuthMode != 'autoApi') ...[
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  'Хеши (через запятую или +)',
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.white.withOpacity(0.65),
                  ),
                ),
              ),
              TextField(
                controller: _totsVkLinksCtl,
                minLines: 2,
                maxLines: 4,
                style: const TextStyle(fontSize: 13),
                decoration: const InputDecoration(
                  hintText: 'hash1,hash2,hash3',
                ),
                onChanged: (_) {
                  setState(() {});
                  _markDirty();
                },
              ),
            ],
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: _buildVkAuthAction(vk),
            ),
            if (_s.totsVkAuthMode == 'autoApi') ...[
              const SizedBox(height: 8),
              InputRow(
                label: 'Воркеров на хеш',
                controller: _autoApiWorkersCtl,
                onChanged: (_) => _markDirty(),
              ),
            ],
          ],
        ),
        const SizedBox(height: 12),
        _totsProviderFrame(
          provider: 'vk-workspace',
          title: _isIos ? 'Workspace Паши' : 'VK Workspace',
          enabled: _s.totsVkWorkspaceEnabled && _totsHasData('vk-workspace'),
          percent: _s.totsVkWorkspacePercent,
          percentController: _totsVkWorkspacePercentCtl,
          onPercent: (value) =>
              setState(() => _s = _s.copyWith(totsVkWorkspacePercent: value)),
          children: const [],
        ),
        _totsProviderFrame(
          provider: 'jazz',
          title: 'Jazz',
          info: jazzInfo,
          enabled: _s.totsJazzEnabled && _totsHasData('jazz'),
          percent: _s.totsJazzPercent,
          percentController: _totsJazzPercentCtl,
          onPercent: (v) =>
              setState(() => _s = _s.copyWith(totsJazzPercent: v)),
          children: [
            _toggleRow('Random name', _s.totsJazzRandomName, (v) {
              setState(() => _s = _s.copyWith(totsJazzRandomName: v));
              _markDirty();
            }),
            InputRow(
              label: 'Название комнаты',
              controller: _totsJazzRoomCtl,
              readOnly: _s.totsJazzRandomName,
              onChanged: (_) => _markDirty(),
            ),
            _totsJsonField(
              'Jazz provider data',
              _totsJazzDataCtl,
              _totsProviderHint(
                'jazz',
                '{"join_link":"https://salutejazz.ru/...","connector_url":"wss://..."}',
              ),
            ),
          ],
        ),
        _totsProviderFrame(
          provider: 'ya-docs',
          title: 'Ya Docs',
          enabled: _s.totsYaDocsEnabled && _totsHasData('ya-docs'),
          percent: _s.totsYaDocsPercent,
          percentController: _totsYaDocsPercentCtl,
          onPercent: (v) =>
              setState(() => _s = _s.copyWith(totsYaDocsPercent: v)),
          children: [
            _totsJsonField(
              'Ya Docs provider data',
              _totsYaDocsDataCtl,
              _totsProviderHint(
                'ya-docs',
                '{"url":"https://...","cookies":{"name":"value"}}',
              ),
            ),
          ],
        ),
        _totsProviderFrame(
          provider: 'mail-docs',
          title: 'Mail Docs',
          enabled: _s.totsMailDocsEnabled && _totsHasData('mail-docs'),
          percent: _s.totsMailDocsPercent,
          percentController: _totsMailDocsPercentCtl,
          onPercent: (v) =>
              setState(() => _s = _s.copyWith(totsMailDocsPercent: v)),
          children: [
            _totsJsonField(
              'Mail Docs provider data',
              _totsMailDocsDataCtl,
              _totsProviderHint(
                'mail-docs',
                '{"url":"https://...","cookies":{"name":"value"}}',
              ),
            ),
          ],
        ),
        _totsProviderFrame(
          provider: 'wb-chat',
          title: 'ВБ Чат',
          enabled: _s.totsWbChatEnabled && _totsHasData('wb-chat'),
          percent: _s.totsWbChatPercent,
          percentController: _totsWbChatPercentCtl,
          onPercent: (value) =>
              setState(() => _s = _s.copyWith(totsWbChatPercent: value)),
          children: [WbChatSessionActions(forRouter: forRouter)],
        ),
        _totsProviderFrame(
          provider: 'max',
          title: _isIos ? 'Мессенджер который нигде не ловит' : 'MAX',
          enabled: _s.totsMaxEnabled && _totsHasData('max'),
          percent: _s.totsMaxPercent,
          percentController: _totsMaxPercentCtl,
          onPercent: (value) =>
              setState(() => _s = _s.copyWith(totsMaxPercent: value)),
          children: [
            if (_isIos)
              _buildBindingManagerButton()
            else
              MaxBindingActions(
                onEnabled: (value) => _setTotsProviderEnabled('max', value),
                onChanged: () {
                  setState(() {});
                  // Привязка только что появилась — сразу включаем провайдер.
                  if (maxBinding.bound && !_s.totsMaxEnabled) {
                    _setTotsProviderEnabled('max', true);
                  }
                },
              ),
            if (forRouter)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  'Для роутера сохраните max-binding.json в каталог данных LaLune.',
                  style: TextStyle(fontSize: 11.5, height: 1.4),
                ),
              ),
          ],
        ),
        _totsProviderFrame(
          provider: 'cups',
          title: 'Cups',
          enabled: _s.totsCupsEnabled && _totsHasData('cups'),
          percent: _s.totsCupsPercent,
          percentController: _totsCupsPercentCtl,
          onPercent: (v) =>
              setState(() => _s = _s.copyWith(totsCupsPercent: v)),
          children: [
            _totsJsonField(
              'Cups provider data',
              _totsCupsDataCtl,
              _totsProviderHint('cups', '{"room_id":"..."}'),
            ),
          ],
        ),
      ],
    );
  }

  /// WDTToR: воркеры кратны 9 (одна группа), как в оригинальном WDTT.
  int _normalizedWdttWorkers() {
    final raw = int.tryParse(_wdttWorkersCtl.text.trim()) ?? 9;
    final clamped = raw.clamp(9, 108);
    return (clamped ~/ 9) * 9;
  }

  Widget _buildWdttBlock(VkTokenState vk) {
    final autoApi = _s.wdttVkAuthMode == 'autoApi';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InputRow(
          label: 'Workers',
          controller: _wdttWorkersCtl,
          onChanged: (_) => _markDirty(),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            'Кратно 9: одна группа = 9 сессий, максимум 108.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
        ),
        _rowDropdown('Обфускация', _s.wdttObfs, const ['audio', 'video'], (v) {
          setState(() => _s = _s.copyWith(wdttObfs: v));
          _markDirty();
        }),
        _rowDropdown(
          _isIos ? 'Режим Мессенджера Паши' : 'Режим VK',
          autoApi ? 'АвтоAPI' : 'Ручное',
          const ['Ручное', 'АвтоAPI'],
          (v) {
            if (v == 'АвтоAPI' && !vk.hasToken) {
              Toast.show(
                context,
                _isIos
                    ? 'Для АвтоAPI требуется авторизация Мессенджера Паши'
                    : 'Для АвтоAPI требуется авторизация ВК',
                isError: true,
              );
              return;
            }
            setState(
              () => _s = _s.copyWith(
                wdttVkAuthMode: v == 'АвтоAPI' ? 'autoApi' : 'manual',
              ),
            );
            _markDirty();
          },
        ),
        if (autoApi) ...[
          InputRow(
            label: 'Воркеров на хеш',
            controller: _autoApiWorkersCtl,
            onChanged: (_) => _markDirty(),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              'Бэкенд создаст VK-звонки через API и подставит их хеши автоматически.',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: Colors.white.withOpacity(0.55),
              ),
            ),
          ),
        ] else
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Text(
              'Хеши берутся из ссылки wdtt:// конфига.',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: Colors.white.withOpacity(0.55),
              ),
            ),
          ),
        const SizedBox(height: 4),
        _buildVkAuthAction(vk),
        const SizedBox(height: 8),
        InputRow(
          label: 'Локальный порт',
          controller: _wdttLocalPortCtl,
          onChanged: (_) => _markDirty(),
        ),
        InputRow(
          label: 'Device ID',
          controller: _wdttDeviceIdCtl,
          onChanged: (_) => _markDirty(),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 4),
          child: Text(
            'Device ID привязывается к паролю на сервере WDTT: оставьте пустым, '
            'чтобы использовать значение по умолчанию.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Text(
          'Пароль подключения и адрес сервера задаются в ссылке wdtt:// самого конфига.',
          style: TextStyle(
            fontSize: 11.5,
            height: 1.4,
            color: Colors.white.withOpacity(0.55),
          ),
        ),
      ],
    );
  }

  /// MRTT: MTU назначает сервер, поэтому отдельного поля MTU нет.
  int _normalizedMrttWorkers() {
    final raw = int.tryParse(_mrttWorkersCtl.text.trim()) ?? 9;
    return raw.clamp(1, 162).toInt();
  }

  Widget _fieldRow(
    String label,
    TextEditingController controller, {
    String? hint,
    String? helper,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: TextField(
        controller: controller,
        style: const TextStyle(fontSize: 13.5),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          helperText: helper,
          helperMaxLines: 4,
          helperStyle: const TextStyle(fontSize: 11.5),
        ),
        onChanged: (_) => _markDirty(),
      ),
    );
  }

  Widget _buildMrttBlock({required bool forRouter}) {
    final bindingProvider = _s.mrttBindingProvider == 'vk'
        ? 'VK'
        : (_s.mrttBindingProvider == 'max' ? 'MAX' : 'Из ссылки');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _ProtocolSettingsLabel('Подключение'),
        const SizedBox(height: 8),
        _fieldRow(
          'Workers',
          _mrttWorkersCtl,
          helper: 'От 1 до 162. MTU назначает сервер — отдельного поля нет.',
        ),
        const SizedBox(height: 12),
        const _ProtocolSettingsLabel('Транспорт и DNS'),
        const SizedBox(height: 6),
        _rowDropdown('Обфускация', _s.mrttObfs, const ['audio', 'video'], (v) {
          setState(() => _s = _s.copyWith(mrttObfs: v));
          _markDirty();
        }),
        _rowDropdown(
          'TURN-транспорт',
          _s.mrttTurnTransport.toUpperCase(),
          const ['UDP', 'TCP'],
          (v) {
            setState(
              () => _s = _s.copyWith(mrttTurnTransport: v.toLowerCase()),
            );
            _markDirty();
          },
        ),
        _rowDropdown(
          'DNS',
          _s.mrttGoDns,
          const [
            'yandex',
            'cloudflare',
            'google',
            'doh-yandex',
            'doh-cloudflare',
            'doh-google',
            'operator',
          ],
          (v) {
            setState(() => _s = _s.copyWith(mrttGoDns: v));
            _markDirty();
          },
        ),
        _rowDropdown(
          'Captcha',
          _s.mrttCaptchaMode,
          const ['auto', 'wv', 'rjs'],
          (v) {
            setState(() => _s = _s.copyWith(mrttCaptchaMode: v));
            _markDirty();
          },
        ),
        _fieldRow(
          'Device ID',
          _mrttDeviceIdCtl,
          hint: 'авто',
          helper: 'Пусто — Device ID выводится автоматически.',
        ),
        _toggleRow('Без DTLS (RTP-obfs)', _s.mrttNotls, (v) {
          setState(() => _s = _s.copyWith(mrttNotls: v));
          _markDirty();
        }),
        _rowDropdown(
          'SRTP',
          _s.mrttNativeSrtp,
          const ['auto', 'dtls', 'wrap'],
          (v) {
            setState(() => _s = _s.copyWith(mrttNativeSrtp: v));
            _markDirty();
          },
        ),
        _fieldRow(
          'Свои TURN-адреса',
          _mrttTurnHostsCtl,
          hint: 'IP или IP:порт через запятую',
          helper: 'Пусто — TURN из VK/MAX.',
        ),
        const SizedBox(height: 14),
        const Divider(height: 1),
        const SizedBox(height: 16),
        const _ProtocolSettingsLabel('Привязка аккаунта'),
        const SizedBox(height: 8),
        _rowDropdown(
          'Серверная привязка',
          bindingProvider,
          const ['Из ссылки', 'VK', 'MAX'],
          (v) {
            setState(
              () => _s = _s.copyWith(
                mrttBindingProvider: v == 'VK'
                    ? 'vk'
                    : (v == 'MAX' ? 'max' : ''),
              ),
            );
            _markDirty();
          },
        ),
        Padding(
          padding: const EdgeInsets.only(left: 4, right: 4, bottom: 6),
          child: Text(
            'Серверная привязка задаётся ссылкой mrtt:// — клиент только выбирает, '
            'к какому привязанному аккаунту подключиться.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
        ),
        _toggleRow(
          _isIos
              ? 'Мессенджер который нигде не ловит (личный аккаунт)'
              : 'MAX (личный аккаунт)',
          _s.mrttMaxEnabled,
          (v) {
            setState(() => _s = _s.copyWith(mrttMaxEnabled: v));
            _markDirty();
          },
        ),
        const SizedBox(height: 6),
        if (_isIos)
          _buildBindingManagerButton()
        else
          MaxBindingActions(
            onEnabled: (value) {
              setState(() => _s = _s.copyWith(mrttMaxEnabled: value));
              _markDirty();
            },
            onChanged: () {
              setState(() {});
              _markDirty();
            },
          ),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            'Личный MAX требует входа на страницу MAX: Chromium на десктопе, '
            '${_isIos ? 'Safari' : 'WebView на Android'}. MAX из серверной привязки работает без локального входа.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
        ),
        if (forRouter)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              'Для роутера сохраните max-binding.json в каталог данных LaLune.',
              style: TextStyle(fontSize: 11.5, height: 1.4),
            ),
          ),
        const SizedBox(height: 10),
        Text(
          'Параметры подключения задаются в ссылке mrtt:// самого конфига.',
          style: TextStyle(
            fontSize: 11.5,
            height: 1.4,
            color: Colors.white.withOpacity(0.55),
          ),
        ),
      ],
    );
  }

  bool? _killSwitch;
  bool _killBusy = false;
  Future<void> _updateKillSwitch([bool? enabled]) async {
    if (_killBusy) return;
    _killBusy = true;
    try {
      final value = await const MethodChannel('com.lalune/native')
          .invokeMethod<bool>('killSwitch', enabled);
      if (mounted) setState(() => _killSwitch = value);
    } catch (_) {
      if (mounted) setState(() => _killSwitch = null);
    } finally {
      _killBusy = false;
    }
  }

  Widget _buildAndroidAdvancedBlock() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_killSwitch != null)
          _toggleRow('Kill Switch', _killSwitch!, _updateKillSwitch)
        else
          TextButton(
            onPressed: () => _updateKillSwitch(),
            child: const Text('Проверить Kill Switch'),
          ),
        const Text(
          'При сбое VPN блокирует трафик других приложений до переподключения '
          'или отключения через уведомление. Автосон при этом выключен. '
          'При остановке процесса защита прекращается.',
          style: TextStyle(fontSize: 11.5, height: 1.4, color: Colors.white70),
        ),
        const SizedBox(height: 12),
        if (_killSwitch != true) ...[
          _toggleRow('Auto-sleep tunnel', _s.androidAutoSleepTunnel, (value) {
            setState(() => _s = _s.copyWith(androidAutoSleepTunnel: value));
            _markDirty();
          }),
          Text(
            'Когда экран выключен, туннель приостанавливается, но ядро '
            'продолжает работать. Без автосна туннель остаётся активным.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
          const SizedBox(height: 12),
        ],
        Text(
          'Кнопка в шторке',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: Colors.white.withOpacity(0.85),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Потяните шторку дважды, нажмите «Изменить» (карандаш) и перетащите '
          'плитку LaLune в панель. Одно нажатие подключает последний выбранный '
          'конфиг, повторное — отключает.',
          style: TextStyle(
            fontSize: 11.5,
            height: 1.4,
            color: Colors.white.withOpacity(0.55),
          ),
        ),
      ],
    );
  }

  Widget _buildCsqttAdvancedBlock() {
    return Column(
      children: [
        _rowDropdown('Obfs', _s.obfs, const ['video', 'audio'], (v) {
          setState(() => _s = _s.copyWith(obfs: v));
          _markDirty();
        }),
        _rowDropdown(
          'Fingerprint',
          _s.fingerprint,
          const ['firefox', 'chrome', 'edge'],
          (v) {
            setState(() => _s = _s.copyWith(fingerprint: v));
            _markDirty();
          },
        ),
        _rowDropdown(
          'Captcha Mode',
          _s.captchaMode,
          const ['auto', 'wv', 'rjs'],
          (v) {
            setState(() => _s = _s.copyWith(captchaMode: v));
            _markDirty();
          },
        ),
        _rowDropdown('Turn Transport', _s.turnTransport, const ['udp', 'tcp'], (
          v,
        ) {
          setState(() => _s = _s.copyWith(turnTransport: v));
          _markDirty();
        }),
        InputRow(
          label: 'Client IDs',
          controller: _clientIdsCtl,
          onChanged: (_) => _markDirty(),
        ),
        if (!_isRovs)
          _toggleRow('Allow hash redistribution', _s.allowHashRedistribution, (
            v,
          ) {
            setState(() => _s = _s.copyWith(allowHashRedistribution: v));
            _markDirty();
          }),
        if (!_isRovs)
          _toggleRow('Validate VK hashes', _s.validateVkHashes, (v) {
            setState(() => _s = _s.copyWith(validateVkHashes: v));
            _markDirty();
          }),
        if (_isCsqtt219) ...[
          const SizedBox(height: 10),
          const _SubHeader('CSQTT 2.1.9'),
          InputRow(
            label: 'Device ID',
            controller: _deviceIdCtl,
            onChanged: (_) => _markDirty(),
          ),
        ],
      ],
    );
  }

  Widget _buildAuthBlock(VkTokenState vk) {
    final hasToken = vk.hasToken;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GlassCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'РЕЖИМ АВТОРИЗАЦИИ',
                style: TextStyle(
                  fontSize: 10.5,
                  letterSpacing: 0.7,
                  fontWeight: FontWeight.w700,
                  color: Colors.white.withOpacity(0.4),
                ),
              ),
              const SizedBox(height: 10),
              _authOption(
                'manual',
                'Ручной',
                'Ввести хеши вручную',
                enabled: true,
                vk: vk,
              ),
              _authOption(
                'autoApi',
                'Авто API',
                _isIos
                    ? 'Создавать звонки через API Мессенджера Паши'
                    : 'Создавать звонки через VK API',
                enabled: hasToken,
                vk: vk,
                stableHint: true,
              ),
              _authOption(
                'autoVk',
                _isIos ? 'Авто Мессенджер Пашки' : 'Авто ВК',
                _isIos
                    ? 'Ядро само авторизуется через Мессенджер Пашки'
                    : 'Ядро само авторизуется через VK',
                enabled: hasToken,
                vk: vk,
              ),
              if (_isRovs)
                _authOption(
                  'vkWorkspace',
                  _isIos ? 'Workspace Паши' : 'VK Workspace',
                  _isIos
                      ? 'Гостевой режим Workspace Паши — хеши и токен не нужны'
                      : 'Гостевой режим VK Workspace — хеши и токен ВК не нужны',
                  enabled: true,
                  vk: vk,
                ),
              if (!_isRovs || defaultTargetPlatform != TargetPlatform.iOS)
                _authOption(
                  'externalHashes',
                  'Внешние хеши',
                  'Скачивать hashes.txt из публичного ZIP на Яндекс Диске при каждом запуске VPN',
                  enabled: true,
                  vk: vk,
                ),
              if (_authMode == 'manual') ...[
                const SizedBox(height: 14),
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    'Хеши (через запятую или +)',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withOpacity(0.65),
                    ),
                  ),
                ),
                TextField(
                  controller: _vkHashesCtl,
                  minLines: 2,
                  maxLines: 4,
                  style: const TextStyle(fontSize: 13),
                  decoration: const InputDecoration(
                    hintText: 'hash1,hash2,hash3',
                  ),
                  onChanged: (_) => _markHashesDirty(),
                ),
              ],
              if (_authMode == 'externalHashes') ...[
                const SizedBox(height: 14),
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    'Публичный ZIP на Яндекс Диске',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withOpacity(0.65),
                    ),
                  ),
                ),
                TextField(
                  controller: _externalHashesUrlCtl,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontSize: 13),
                  decoration: const InputDecoration(
                    hintText: 'https://disk.yandex.ru/d/AbCdEf123456',
                    helperText: 'В ZIP должен находиться hashes.txt. Архив скачивается заново перед каждым подключением.',
                    helperMaxLines: 3,
                    helperStyle: TextStyle(fontSize: 10.5),
                  ),
                  onChanged: (_) => _markDirty(),
                ),
              ],
              const SizedBox(height: 12),
              _buildVkAuthAction(vk),
              if (vk.fetching) ...[
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  value: vk.progress / 100.0,
                  backgroundColor: Colors.white.withOpacity(0.1),
                  valueColor: const AlwaysStoppedAnimation(Color(0xFFE5484D)),
                  minHeight: 4,
                ),
                const SizedBox(height: 6),
                Text(
                  vk.message,
                  style: TextStyle(
                    fontSize: 11,
                    color: Colors.white.withOpacity(0.6),
                  ),
                ),
              ],
            ],
          ),
        ),
        if (_authMode == 'autoApi') ...[
          const SizedBox(height: 14),
          GlassCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'АВТО API',
                  style: TextStyle(
                    fontSize: 10.5,
                    letterSpacing: 0.7,
                    fontWeight: FontWeight.w700,
                    color: Colors.white.withOpacity(0.4),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    SizedBox(
                      width: 170,
                      child: Text(
                        'Воркеров на хеш',
                        style: TextStyle(color: Colors.white.withOpacity(0.7)),
                      ),
                    ),
                    Expanded(
                      child: TextField(
                        controller: _autoApiWorkersCtl,
                        keyboardType: TextInputType.number,
                        style: const TextStyle(fontSize: 13.5),
                        decoration: const InputDecoration(
                          hintText: '9',
                          helperText: 'От 9 до 27',
                          helperStyle: TextStyle(fontSize: 10.5),
                        ),
                        onChanged: (_) => _markDirty(),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildExperimentalBlock({required RouterState routerState}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        OutlinedButton.icon(
          onPressed: () => showDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (_) => const DeployPanelDialog(),
          ),
          icon: const Icon(Icons.cloud_upload_outlined),
          label: const Text('Деплой на сервер'),
        ),

        if (_isDesktop) ...[
          _toggleRow('Режим SOCKS5 вместо TUN', _desktopSocks5Mode, (v) {
            setState(() => _desktopSocks5Mode = v);
            _markDirty();
          }),
          Padding(
            padding: const EdgeInsets.only(left: 4, right: 4, bottom: 6),
            child: Text(
              'Только Windows/Linux, для CSQTT/CSQTTR. Ядро по-прежнему отдаёт raw IP через локальный UDP, '
              'но системный default route не меняется: трафик SOCKS5 направляется в этот UDP-туннель через служебный TUN.',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: Colors.white.withOpacity(0.55),
              ),
            ),
          ),
        ],
        _toggleRow('Раздавать VPN', _shareVpn, (v) {
          setState(() => _shareVpn = v);
          _markDirty();
        }),
        Padding(
          padding: const EdgeInsets.only(left: 4, right: 4, bottom: 6),
          child: Text(
            _isDesktop
                ? (_desktopSocks5Mode
                      ? 'В режиме SOCKS5: выключено — слушает только 127.0.0.1; включено — 0.0.0.0 для устройств в LAN. Порт виден в /vpn/status как socks5Port.'
                      : 'На ПК «Раздавать VPN» используется вместе с режимом SOCKS5 для CSQTT/CSQTTR.')
                : 'Открывает SOCKS5-прокси на случайном свободном порту (не 1080). Порт виден в /vpn/status как socks5Port.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.5,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
        ),
        _toggleRow('Показывать логи ядра', _showCoreLogs, (v) {
          setState(() => _showCoreLogs = v);
          _markDirty();
        }),
        _toggleRow('Enable SmartTunnel', _enableSmartTunnel, (v) {
          setState(() => _enableSmartTunnel = v);
          _markDirty();
        }),
        _toggleRow('Предварительные обновления', _previewUpdates, (v) {
          setState(() => _previewUpdates = v);
          _markDirty();
        }),
        Padding(
          padding: const EdgeInsets.only(left: 4, right: 4, bottom: 6),
          child: Text(
            'Включает канал pre-release: приложение будет предлагать сборки из main раньше стабильного релиза.',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.5,
              color: Colors.white.withOpacity(0.55),
            ),
          ),
        ),
        const SizedBox(height: 14),
        const Divider(height: 1),
        const SizedBox(height: 14),
        Text(
          'РОУТЕРЫ',
          style: TextStyle(
            fontSize: 10.5,
            letterSpacing: 0.7,
            fontWeight: FontWeight.w700,
            color: Colors.white.withOpacity(0.4),
          ),
        ),
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            onPressed: _onOpenWrtTap,
            icon: const Icon(Icons.router, size: 16),
            label: const Text('Подключить роутер (OpenWRT / Keenetic)'),
            style: ElevatedButton.styleFrom(
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
        ),
        if (routerState.activeRouter != null) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF2E7D32).withOpacity(0.18),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: const Color(0xFF2E7D32).withOpacity(0.55),
              ),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.check_circle,
                  size: 16,
                  color: Color(0xFF7CFF9A),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Подключено к '
                    '${routerState.activeRouter!.displayName}',
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: _onDisconnectRouter,
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.redAccent,
                  ),
                  child: const Text('Отключить'),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        if (routerState.savedRouters.isEmpty)
          Text(
            'Сохранённых роутеров нет',
            style: TextStyle(
              fontSize: 11.5,
              color: Colors.white.withOpacity(0.45),
            ),
          )
        else
          ...routerState.savedRouters.map((r) {
            final active = routerState.activeRouter?.ip == r.ip;
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: active
                      ? const Color(0xFF2FBF71).withOpacity(0.14)
                      : Colors.white.withOpacity(0.03),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: active
                        ? const Color(0xFF2FBF71).withOpacity(0.5)
                        : Colors.white.withOpacity(0.08),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.router, size: 16, color: Colors.white70),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            r.displayName,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '${r.ip}:1062',
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.white.withOpacity(0.55),
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Удалить',
                      onPressed: () => _onRemoveRouter(r),
                      iconSize: 16,
                      icon: Icon(
                        Icons.delete_outline,
                        color: Colors.white.withOpacity(0.5),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }),
      ],
    );
  }

  Widget _authOption(
    String value,
    String title,
    String subtitle, {
    required bool enabled,
    required VkTokenState vk,
    bool stableHint = false,
  }) {
    final selected = _authMode == value;
    final opacity = enabled ? 1.0 : 0.4;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Opacity(
        opacity: opacity,
        child: InkWell(
          onTap: enabled ? () => _setAuthMode(value, vk) : null,
          borderRadius: BorderRadius.circular(10),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: selected
                  ? const Color(0xFF2FBF71).withOpacity(0.18)
                  : Colors.white.withOpacity(0.02),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: selected
                    ? const Color(0xFF2FBF71).withOpacity(0.55)
                    : Colors.white.withOpacity(0.08),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                  size: 18,
                  color: selected
                      ? const Color(0xFF2FBF71)
                      : Colors.white.withOpacity(0.4),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            title,
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (stableHint) ...[
                            const SizedBox(width: 4),
                            Tooltip(
                              message: 'Самый стабильный режим',
                              child: InkResponse(
                                radius: 16,
                                onTap: () => Toast.show(
                                  context,
                                  'Это самый стабильный режим авторизации. Авто ВК может работать нестабильно.',
                                ),
                                child: const Padding(
                                  padding: EdgeInsets.all(3),
                                  child: Icon(
                                    Icons.error_outline,
                                    size: 17,
                                    color: Color(0xFF55D187),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: Colors.white.withOpacity(0.55),
                        ),
                      ),
                    ],
                  ),
                ),
                if (!enabled)
                  Icon(
                    Icons.lock_outline,
                    size: 14,
                    color: Colors.white.withOpacity(0.5),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLoginButton(VkTokenState vk) {
    if (vk.fetching) {
      return SizedBox(
        width: double.infinity,
        child: OutlinedButton(
          onPressed: null,
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 10),
              Text('Ожидание... ${vk.progress}%'),
            ],
          ),
        ),
      );
    }
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton.icon(
        onPressed: _onLoginTap,
        icon: const Icon(Icons.login, size: 16),
        label: const Text('Войти'),
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.white,
          side: BorderSide(color: Colors.white.withOpacity(0.2)),
          padding: const EdgeInsets.symmetric(vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
      ),
    );
  }

  Widget _buildTokenActiveBadge() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF7CFF9A).withOpacity(0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF7CFF9A).withOpacity(0.45)),
      ),
      child: Row(
        children: [
          const Expanded(
            child: Text(
              'Активно',
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
            ),
          ),
          IconButton(
            tooltip: 'Сбросить токен',
            onPressed: () async {
              await ref.read(vkProvider.notifier).deleteToken();
              if (!mounted) return;
              setState(() => _authMode = 'manual');
              Toast.show(
                context,
                _isIos ? 'Токен Мессенджера Паши удалён' : 'Токен ВК удалён',
              );
            },
            icon: const Icon(Icons.delete_outline, size: 18),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, left: 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.6,
          color: Colors.white.withOpacity(0.55),
        ),
      ),
    );
  }

  Widget _rowDropdown(
    String label,
    String value,
    List<String> items,
    ValueChanged<String> onChanged,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Flexible(
            flex: 2,
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.white.withOpacity(0.7)),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 3,
            child: GlassSelectField(
              value: items.contains(value) ? value : items.first,
              items: items,
              title: label,
              onChanged: onChanged,
            ),
          ),
        ],
      ),
    );
  }

  Widget _toggleRow(String label, bool value, ValueChanged<bool> onChanged) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(color: Colors.white.withOpacity(0.7)),
            ),
          ),
          Switch(
            value: value,
            onChanged: onChanged,
            activeColor: const Color(0xFFE5484D),
          ),
        ],
      ),
    );
  }
}

class _ProtocolSettingsLabel extends StatelessWidget {
  const _ProtocolSettingsLabel(this.label);

  final String label;

  @override
  Widget build(BuildContext context) => Text(
    label,
    style: Theme.of(context).textTheme.labelLarge
        ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
  );
}

class _SubHeader extends StatelessWidget {
  final String text;
  const _SubHeader(this.text);
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 4, left: 2),
      child: Text(
        text.toUpperCase(),
        style: TextStyle(
          fontSize: 10.5,
          letterSpacing: 0.7,
          fontWeight: FontWeight.w700,
          color: Colors.white.withOpacity(0.4),
        ),
      ),
    );
  }
}

class _AndroidAppsPickerDialog extends StatefulWidget {
  final List<Map<String, dynamic>> installedApps;
  final Set<String> initialSelected;

  const _AndroidAppsPickerDialog({
    required this.installedApps,
    required this.initialSelected,
  });

  @override
  State<_AndroidAppsPickerDialog> createState() =>
      _AndroidAppsPickerDialogState();
}

class _AndroidAppsPickerDialogState extends State<_AndroidAppsPickerDialog> {
  final _searchCtl = TextEditingController();
  late final Set<String> _selected = Set<String>.from(widget.initialSelected);
  String _query = '';
  bool _onlySelected = false;

  @override
  void dispose() {
    _searchCtl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final q = _query.trim().toLowerCase();
    final filteredApps = widget.installedApps.where((app) {
      final packageName = app['packageName'].toString();
      if (_onlySelected && !_selected.contains(packageName)) {
        return false;
      }
      if (q.isEmpty) return true;
      final label = (app['label'] ?? packageName).toString().toLowerCase();
      return label.contains(q) || packageName.toLowerCase().contains(q);
    }).toList();

    return GlassAlertDialog(
      title: const Text('Приложения для маршрутизации'),
      content: SizedBox(
        width: 460,
        height: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _searchCtl,
              onChanged: (value) => setState(() => _query = value),
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                hintText: 'Поиск по названию или package name',
                hintStyle: TextStyle(color: Colors.white.withOpacity(0.45)),
                prefixIcon: const Icon(Icons.search, color: Colors.white54),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear, color: Colors.white54),
                        onPressed: () {
                          _searchCtl.clear();
                          setState(() => _query = '');
                        },
                      ),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Text(
                  'Выбрано: ${_selected.length}',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.65),
                    fontSize: 12,
                  ),
                ),
                const Spacer(),
                FilterChip(
                  label: const Text('Выбранные'),
                  selected: _onlySelected,
                  onSelected: (value) => setState(() => _onlySelected = value),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: filteredApps.isEmpty
                  ? Center(
                      child: Text(
                        'Приложения не найдены',
                        style: TextStyle(color: Colors.white.withOpacity(0.55)),
                      ),
                    )
                  : ListView.builder(
                      itemCount: filteredApps.length,
                      itemBuilder: (_, index) {
                        final app = filteredApps[index];
                        final packageName = app['packageName'].toString();
                        final label = (app['label'] ?? packageName).toString();
                        final isSystem = app['isSystem'] == true;
                        final checked = _selected.contains(packageName);
                        return CheckboxListTile(
                          value: checked,
                          dense: true,
                          controlAffinity: ListTileControlAffinity.leading,
                          activeColor: const Color(0xFFE5484D),
                          title: Text(
                            label,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            isSystem ? '$packageName • системное' : packageName,
                            style: TextStyle(
                              color: Colors.white.withOpacity(0.5),
                              fontSize: 11,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                          onChanged: (value) {
                            setState(() {
                              if (value == true) {
                                _selected.add(packageName);
                              } else {
                                _selected.remove(packageName);
                              }
                            });
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Отмена'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.pop(context, _selected),
          child: const Text('Применить'),
        ),
      ],
    );
  }
}
