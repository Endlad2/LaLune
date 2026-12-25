// SPDX-License-Identifier: Apache-2.0
// Device ID применяется только для CSQTT 2.1.9.

const int kDefaultWorkers = 9;
const int kMinWorkers = 1;
const int kMaxWorkers = 127;
const int kDefaultAutoApiWorkers = 9;
const int kMinAutoApiWorkers = 9;
const int kMaxAutoApiWorkers = 27;

class Settings {
  final Map<String, dynamic> rovsSettings;
  final Map<String, dynamic> dnsProfiles;
  final List<String> dnsSupportedTypes;
  final List<String>? dnsSupportedProtocols;

  static const _rovsKeys = <String>[
    'peer', 'password', 'vkHashes', 'workers', 'autoWorkers',
    'autoApiWorkers', 'authMode', 'externalHashesUrl', 'obfs',
    'fingerprint', 'clientIds', 'captchaMode', 'vkAuthMode',
    'turnTransport', 'turnHost', 'turnPort', 'validateVkHashes',
    'allowHashRedistribution', 'enableSmartTunnel', 'showCoreLogs',
    'shareVpn', 'desktopSocks5Mode', 'ipRoutingMode', 'ipRoutingIps',
    'iosRoutingDomains',
    'androidAppRoutingMode', 'androidVpnApps', 'androidAutoSleepTunnel',
  ];

  Settings forRovs() {
    final values = toJson();
    final defaults = Settings(workers: 10, autoApiWorkers: 10).toJson();
    for (final key in _rovsKeys) {
      values[key] = rovsSettings[key] ?? defaults[key];
    }
    return Settings.fromJson(values);
  }

  Settings storeRovsView(Settings persisted) {
    final values = toJson();
    final original = persisted.toJson();
    final nested = <String, dynamic>{...persisted.rovsSettings};
    for (final key in _rovsKeys) {
      nested[key] = values[key];
      values[key] = original[key];
    }
    values['rovsSettings'] = nested;
    return Settings.fromJson(values);
  }

  // CSQTT
  final String peer;
  final String vkHashes;
  final String vkJsToken;
  final String deviceId;
  final int workers;
  final bool autoWorkers;
  final int autoApiWorkers;
  final String password;
  final String obfs;
  final String fingerprint;
  final String clientIds;
  final String authMode;
  final String externalHashesUrl;
  final String turnTransport;
  final String turnHost;
  final String turnPort;
  final String captchaMode;
  final String vkAuthMode;
  final bool allowHashRedistribution;
  final bool validateVkHashes;

  // ToTS
  final int totsWorkers;
  final int totsMtu;
  final bool totsRelayOnly;
  final bool totsVkEnabled;
  final bool totsJazzEnabled;
  final bool totsYaDocsEnabled;
  final bool totsMailDocsEnabled;
  final bool totsCupsEnabled;
  final bool totsWbChatEnabled;
  final bool totsMaxEnabled;
  final int totsVkPercent;
  final int totsJazzPercent;
  final int totsYaDocsPercent;
  final int totsMailDocsPercent;
  final int totsCupsPercent;
  final int totsWbChatPercent;
  final int totsMaxPercent;
  final String totsVkAuthMode;
  final String totsVkCallLinks;
  final bool totsVkWorkspaceEnabled;
  final int totsVkWorkspacePercent;
  final String totsJazzRoomName;
  final bool totsJazzRandomName;
  final String totsJazzData;
  final String totsYaDocsData;
  final String totsMailDocsData;
  final String totsCupsData;
  // Dion
  final bool totsDionEnabled;
  final int totsDionPercent;
  final bool totsDionUseSrtp;
  final String totsDionCustomTurn;


  // WDTToR (WDTT)
  final int wdttWorkers;
  final String wdttObfs;
  final String wdttVkAuthMode;
  final int wdttLocalPort;
  final String wdttDeviceId;

  // MRTT
  final int mrttWorkers;
  final String mrttObfs; // audio | video
  final String mrttTurnTransport; // udp | tcp
  final String mrttGoDns;
  final String mrttCaptchaMode; // auto | wv | rjs
  final String mrttDeviceId;
  final bool mrttNotls;
  final String mrttNativeSrtp; // auto | dtls | wrap
  final String mrttTurnHosts;
  final bool mrttMaxEnabled;
  final String mrttBindingProvider; // '' = из ссылки, vk, max

  // Экспериментальное
  final bool enableSmartTunnel;
  final bool showCoreLogs;
  final bool shareVpn;
  final bool desktopSocks5Mode;
  final bool previewUpdates;

  // Global split tunneling (shared by all protocols).
  final String ipRoutingMode; // blacklist: listed IPs bypass VPN; whitelist: only listed IPs use VPN.
  final String ipRoutingIps; // one IPv4/IPv6 address or CIDR per line.
  final String iosRoutingDomains; // domain suffixes used by native iOS cores.
  final String androidAppRoutingMode; // blacklist: selected apps bypass VPN; whitelist: only selected apps use VPN.
  final List<String> androidVpnApps;
  final bool androidAutoSleepTunnel;

  Settings({
    this.rovsSettings = const {},
    this.peer = '',
    this.vkHashes = '',
    this.vkJsToken = '',
    this.deviceId = 'unknown',
    this.workers = kDefaultWorkers,
    this.autoWorkers = false,
    this.autoApiWorkers = kDefaultAutoApiWorkers,
    this.password = '',
    this.obfs = 'video',
    this.fingerprint = 'firefox',
    this.clientIds = '8202606,6287487',
    this.authMode = 'manual',
    this.externalHashesUrl = '',
    this.turnTransport = 'udp',
    this.turnHost = '',
    this.turnPort = '',
    this.captchaMode = 'auto',
    this.vkAuthMode = 'vkcalls',
    this.allowHashRedistribution = false,
    this.validateVkHashes = false,
    this.totsWorkers = 1,
    this.totsMtu = 1200,
    this.totsRelayOnly = false,
    this.totsVkEnabled = true,
    this.totsJazzEnabled = true,
    this.totsYaDocsEnabled = true,
    this.totsMailDocsEnabled = true,
    this.totsCupsEnabled = true,
    this.totsWbChatEnabled = true,
    this.totsMaxEnabled = true,
    this.totsVkPercent = 100,
    this.totsJazzPercent = 0,
    this.totsYaDocsPercent = 0,
    this.totsMailDocsPercent = 0,
    this.totsCupsPercent = 0,
    this.totsWbChatPercent = 100,
    this.totsMaxPercent = 100,
    this.totsVkAuthMode = 'manual',
    this.totsVkCallLinks = '',
    this.totsVkWorkspaceEnabled = true,
    this.totsVkWorkspacePercent = 100,
    this.totsJazzRoomName = '',
    this.totsJazzRandomName = true,
    this.totsJazzData = '',
    this.totsYaDocsData = '',
    this.totsMailDocsData = '',
    this.totsCupsData = '',
    this.totsDionEnabled = false,
    this.totsDionPercent = 0,
    this.totsDionUseSrtp = false,
    this.totsDionCustomTurn = '',
    this.wdttWorkers = 9,
    this.wdttObfs = 'audio',
    this.wdttVkAuthMode = 'manual',
    this.wdttLocalPort = 9000,
    this.wdttDeviceId = '',
    this.mrttWorkers = 9,
    this.mrttObfs = 'audio',
    this.mrttTurnTransport = 'udp',
    this.mrttGoDns = 'yandex',
    this.mrttCaptchaMode = 'auto',
    this.mrttDeviceId = '',
    this.mrttNotls = false,
    this.mrttNativeSrtp = 'auto',
    this.mrttTurnHosts = '',
    this.mrttMaxEnabled = false,
    this.mrttBindingProvider = '',
    this.enableSmartTunnel = false,
    this.showCoreLogs = false,
    this.shareVpn = false,
    this.desktopSocks5Mode = false,
    this.previewUpdates = false,
    this.ipRoutingMode = 'blacklist',
    this.ipRoutingIps = '',
    this.iosRoutingDomains = '',
    this.androidAppRoutingMode = 'blacklist',
    this.dnsProfiles = const {},
    this.dnsSupportedTypes = const [],
    this.dnsSupportedProtocols,
    this.androidVpnApps = const [],
    this.androidAutoSleepTunnel = true,
  });

  factory Settings.fromJson(Map<String, dynamic> j) {
    var w = ((j['workers'] ?? kDefaultWorkers) as num).toInt();
    if (w < kMinWorkers) w = kMinWorkers;
    if (w > kMaxWorkers) w = kMaxWorkers;

    var aw = ((j['autoApiWorkers'] ?? kDefaultAutoApiWorkers) as num).toInt();
    if (aw < kMinAutoApiWorkers) aw = kMinAutoApiWorkers;
    if (aw > kMaxAutoApiWorkers) aw = kMaxAutoApiWorkers;

    return Settings(
      rovsSettings: j['rovsSettings'] is Map
          ? Map<String, dynamic>.from(j['rovsSettings'] as Map)
          : const {},
      peer: (j['peer'] ?? '') as String,
      vkHashes: (j['vkHashes'] ?? '') as String,
      vkJsToken: (j['vkJsToken'] ?? '') as String,
      deviceId: (j['deviceId'] ?? 'unknown') as String,
      workers: w,
      autoWorkers: (j['autoWorkers'] ?? false) as bool,
      autoApiWorkers: aw,
      password: (j['password'] ?? '') as String,
      obfs: (j['obfs'] ?? 'video') as String,
      fingerprint: (j['fingerprint'] ?? 'firefox') as String,
      clientIds: (j['clientIds'] ?? '8202606,6287487') as String,
      authMode: (j['authMode'] ?? 'manual') as String,
      externalHashesUrl: (j['externalHashesUrl'] ?? '') as String,
      turnTransport: (j['turnTransport'] ?? 'udp') as String,
      turnHost: (j['turnHost'] ?? '') as String,
      turnPort: (j['turnPort'] ?? '') as String,
      captchaMode: (j['captchaMode'] ?? 'auto') as String,
      vkAuthMode: (j['vkAuthMode'] ?? 'vkcalls') as String,
      allowHashRedistribution: (j['allowHashRedistribution'] ?? false) as bool,
      validateVkHashes: (j['validateVkHashes'] ?? false) as bool,
      totsWorkers: ((j['totsWorkers'] ?? 1) as num).toInt().clamp(1, 256).toInt(),
      totsMtu: ((j['totsMtu'] ?? 1200) as num).toInt().clamp(576, 1400).toInt(),
      totsRelayOnly: (j['totsRelayOnly'] ?? false) as bool,
      totsVkEnabled: (j['totsVkEnabled'] ?? true) as bool,
      totsJazzEnabled: (j['totsJazzEnabled'] ?? true) as bool,
      totsYaDocsEnabled: (j['totsYaDocsEnabled'] ?? true) as bool,
      totsMailDocsEnabled: (j['totsMailDocsEnabled'] ?? true) as bool,
      totsCupsEnabled: (j['totsCupsEnabled'] ?? true) as bool,
      totsWbChatEnabled: (j['totsWbChatEnabled'] ?? true) as bool,
      totsMaxEnabled: (j['totsMaxEnabled'] ?? true) as bool,
      totsVkPercent: ((j['totsVkPercent'] ?? 100) as num).toInt().clamp(0, 100).toInt(),
      totsJazzPercent: ((j['totsJazzPercent'] ?? 0) as num).toInt().clamp(0, 100).toInt(),
      totsYaDocsPercent: ((j['totsYaDocsPercent'] ?? 0) as num).toInt().clamp(0, 100).toInt(),
      totsMailDocsPercent: ((j['totsMailDocsPercent'] ?? 0) as num).toInt().clamp(0, 100).toInt(),
      totsCupsPercent: ((j['totsCupsPercent'] ?? 0) as num).toInt().clamp(0, 100).toInt(),
      totsWbChatPercent: ((j['totsWbChatPercent'] ?? 100) as num).toInt().clamp(0, 100).toInt(),
      totsMaxPercent: ((j['totsMaxPercent'] ?? 100) as num).toInt().clamp(0, 100).toInt(),
      totsVkAuthMode: (j['totsVkAuthMode'] ?? 'manual') as String,
      totsVkCallLinks: (j['totsVkCallLinks'] ?? '') as String,
      totsVkWorkspaceEnabled: (j['totsVkWorkspaceEnabled'] ?? true) as bool,
      totsVkWorkspacePercent: ((j['totsVkWorkspacePercent'] ?? 100) as num).toInt().clamp(0, 100).toInt(),
      totsDionEnabled: j['totsDionEnabled'] == true,
      totsDionPercent: (j['totsDionPercent'] is num
              ? (j['totsDionPercent'] as num).toInt()
              : 0)
          .clamp(0, 100)
          .toInt(),
      totsDionUseSrtp: j['totsDionUseSrtp'] == true,
      totsDionCustomTurn: j['totsDionCustomTurn'] is String
          ? j['totsDionCustomTurn'] as String
          : '',
      totsJazzRoomName: (j['totsJazzRoomName'] ?? '') as String,
      totsJazzRandomName: (j['totsJazzRandomName'] ?? true) as bool,
      totsJazzData: (j['totsJazzData'] ?? '') as String,
      totsYaDocsData: (j['totsYaDocsData'] ?? '') as String,
      totsMailDocsData: (j['totsMailDocsData'] ?? '') as String,
      totsCupsData: (j['totsCupsData'] ?? '') as String,
      wdttWorkers: ((j['wdttWorkers'] ?? 9) as num).toInt().clamp(9, 108).toInt(),
      wdttObfs: (j['wdttObfs'] ?? 'audio') as String,
      wdttVkAuthMode: (j['wdttVkAuthMode'] ?? 'manual') as String,
      wdttLocalPort: ((j['wdttLocalPort'] ?? 9000) as num).toInt().clamp(1, 65535).toInt(),
      wdttDeviceId: (j['wdttDeviceId'] ?? '') as String,
      mrttWorkers:
          ((j['mrttWorkers'] ?? 9) as num).toInt().clamp(1, 162).toInt(),
      mrttObfs: (j['mrttObfs'] ?? 'audio') as String,
      mrttTurnTransport: (j['mrttTurnTransport'] ?? 'udp') as String,
      mrttGoDns: (j['mrttGoDns'] ?? 'yandex') as String,
      mrttCaptchaMode: (j['mrttCaptchaMode'] ?? 'auto') as String,
      mrttDeviceId: (j['mrttDeviceId'] ?? '') as String,
      mrttNotls: (j['mrttNotls'] ?? false) as bool,
      mrttNativeSrtp: (j['mrttNativeSrtp'] ?? 'auto') as String,
      mrttTurnHosts: (j['mrttTurnHosts'] ?? '') as String,
      mrttMaxEnabled: (j['mrttMaxEnabled'] ?? false) as bool,
      mrttBindingProvider: (j['mrttBindingProvider'] ?? '') as String,
      enableSmartTunnel: (j['enableSmartTunnel'] ?? false) as bool,
      showCoreLogs: (j['showCoreLogs'] ?? false) as bool,
      shareVpn: (j['shareVpn'] ?? false) as bool,
      desktopSocks5Mode: (j['desktopSocks5Mode'] ?? false) as bool,
      previewUpdates: (j['previewUpdates'] ?? false) as bool,
      ipRoutingMode: (j['ipRoutingMode'] ?? 'blacklist') as String,
      ipRoutingIps: (j['ipRoutingIps'] ?? '') as String,
      iosRoutingDomains: (j['iosRoutingDomains'] ?? '') as String,
      androidAppRoutingMode: (j['androidAppRoutingMode'] ?? 'blacklist') as String,
      dnsProfiles: j['dns_profiles'] is Map
          ? Map<String, dynamic>.from(j['dns_profiles'] as Map)
          : const {},
      dnsSupportedProtocols: j['dns_supported_protocols'] is List
          ? (j['dns_supported_protocols'] as List).whereType<String>().toList()
          : null,
      dnsSupportedTypes: j['dns_supported_types'] is List
          ? (j['dns_supported_types'] as List).whereType<String>().toList()
          : const [],
      androidVpnApps: ((j['androidVpnApps'] ?? const []) as List).map((v) => v.toString()).toList(),
      androidAutoSleepTunnel: (j['androidAutoSleepTunnel'] ?? true) as bool,
    );
  }

  Map<String, dynamic> toJson() => {
        'rovsSettings': rovsSettings,
        'peer': peer,
        'vkHashes': vkHashes,
        'vkJsToken': vkJsToken,
        'deviceId': deviceId,
        'workers': workers,
        'autoWorkers': autoWorkers,
        'autoApiWorkers': autoApiWorkers,
        'password': password,
        'obfs': obfs,
        'fingerprint': fingerprint,
        'clientIds': clientIds,
        'authMode': authMode,
        'externalHashesUrl': externalHashesUrl,
        'turnTransport': turnTransport,
        'turnHost': turnHost,
        'turnPort': turnPort,
        'captchaMode': captchaMode,
        'vkAuthMode': vkAuthMode,
        'allowHashRedistribution': allowHashRedistribution,
        'validateVkHashes': validateVkHashes,
        'totsWorkers': totsWorkers,
        'totsMtu': totsMtu,
        'totsRelayOnly': totsRelayOnly,
        'totsVkEnabled': totsVkEnabled,
        'totsJazzEnabled': totsJazzEnabled,
        'totsYaDocsEnabled': totsYaDocsEnabled,
        'totsMailDocsEnabled': totsMailDocsEnabled,
        'totsCupsEnabled': totsCupsEnabled,
        'totsWbChatEnabled': totsWbChatEnabled,
        'totsMaxEnabled': totsMaxEnabled,
        'totsVkPercent': totsVkPercent,
        'totsJazzPercent': totsJazzPercent,
        'totsYaDocsPercent': totsYaDocsPercent,
        'totsMailDocsPercent': totsMailDocsPercent,
        'totsCupsPercent': totsCupsPercent,
        'totsWbChatPercent': totsWbChatPercent,
        'totsMaxPercent': totsMaxPercent,
        'totsVkAuthMode': totsVkAuthMode,
        'totsVkCallLinks': totsVkCallLinks,
        'totsVkWorkspaceEnabled': totsVkWorkspaceEnabled,
        'totsVkWorkspacePercent': totsVkWorkspacePercent,
        'totsDionEnabled': totsDionEnabled,
        'totsDionPercent': totsDionPercent,
        'totsDionUseSrtp': totsDionUseSrtp,
        'totsDionCustomTurn': totsDionCustomTurn,
        'totsJazzRoomName': totsJazzRoomName,
        'totsJazzRandomName': totsJazzRandomName,
        'totsJazzData': totsJazzData,
        'totsYaDocsData': totsYaDocsData,
        'totsMailDocsData': totsMailDocsData,
        'totsCupsData': totsCupsData,
      'wdttWorkers': wdttWorkers,
      'wdttObfs': wdttObfs,
      'wdttVkAuthMode': wdttVkAuthMode,
      'wdttLocalPort': wdttLocalPort,
      'wdttDeviceId': wdttDeviceId,
      'mrttWorkers': mrttWorkers,
      'mrttObfs': mrttObfs,
      'mrttTurnTransport': mrttTurnTransport,
      'mrttGoDns': mrttGoDns,
      'mrttCaptchaMode': mrttCaptchaMode,
      'mrttDeviceId': mrttDeviceId,
      'mrttNotls': mrttNotls,
      'mrttNativeSrtp': mrttNativeSrtp,
      'mrttTurnHosts': mrttTurnHosts,
      'mrttMaxEnabled': mrttMaxEnabled,
      'mrttBindingProvider': mrttBindingProvider,
        'enableSmartTunnel': enableSmartTunnel,
        'showCoreLogs': showCoreLogs,
        'shareVpn': shareVpn,
        'desktopSocks5Mode': desktopSocks5Mode,
        'previewUpdates': previewUpdates,
        'ipRoutingMode': ipRoutingMode,
        'ipRoutingIps': ipRoutingIps,
        'iosRoutingDomains': iosRoutingDomains,
        'androidAppRoutingMode': androidAppRoutingMode,
        'dns_profiles': dnsProfiles,
        if (dnsSupportedTypes.isNotEmpty)
          'dns_supported_types': dnsSupportedTypes,
        if (dnsSupportedProtocols != null)
          'dns_supported_protocols': dnsSupportedProtocols,
        'androidVpnApps': androidVpnApps,
        'androidAutoSleepTunnel': androidAutoSleepTunnel,
      };

  Settings copyWith({
    Map<String, dynamic>? rovsSettings,
    String? peer,
    String? vkHashes,
    String? vkJsToken,
    String? deviceId,
    int? workers,
    bool? autoWorkers,
    int? autoApiWorkers,
    String? password,
    String? obfs,
    String? fingerprint,
    String? clientIds,
    String? authMode,
    String? externalHashesUrl,
    String? turnTransport,
    String? turnHost,
    String? turnPort,
    String? captchaMode,
    String? vkAuthMode,
    bool? allowHashRedistribution,
    bool? validateVkHashes,
    int? totsWorkers,
    int? totsMtu,
    bool? totsRelayOnly,
    bool? totsVkEnabled,
    bool? totsJazzEnabled,
    bool? totsYaDocsEnabled,
    bool? totsMailDocsEnabled,
    bool? totsCupsEnabled,
    bool? totsWbChatEnabled,
    bool? totsMaxEnabled,
    int? totsVkPercent,
    int? totsJazzPercent,
    int? totsYaDocsPercent,
    int? totsMailDocsPercent,
    int? totsCupsPercent,
    int? totsWbChatPercent,
    int? totsMaxPercent,
    String? totsVkAuthMode,
    String? totsVkCallLinks,
    bool? totsVkWorkspaceEnabled,
    int? totsVkWorkspacePercent,
    bool? totsDionEnabled,
    int? totsDionPercent,
    bool? totsDionUseSrtp,
    String? totsDionCustomTurn,
    String? totsJazzRoomName,
    bool? totsJazzRandomName,
    String? totsJazzData,
    String? totsYaDocsData,
    String? totsMailDocsData,
    String? totsCupsData,
    int? wdttWorkers,
    String? wdttObfs,
    String? wdttVkAuthMode,
    int? wdttLocalPort,
    String? wdttDeviceId,
    int? mrttWorkers,
    String? mrttObfs,
    String? mrttTurnTransport,
    String? mrttGoDns,
    String? mrttCaptchaMode,
    String? mrttDeviceId,
    bool? mrttNotls,
    String? mrttNativeSrtp,
    String? mrttTurnHosts,
    bool? mrttMaxEnabled,
    String? mrttBindingProvider,
    bool? enableSmartTunnel,
    bool? showCoreLogs,
    bool? shareVpn,
    bool? desktopSocks5Mode,
    bool? previewUpdates,
    String? ipRoutingMode,
    String? ipRoutingIps,
    String? iosRoutingDomains,
    String? androidAppRoutingMode,
    Map<String, dynamic>? dnsProfiles,
    List<String>? dnsSupportedTypes,
    List<String>? dnsSupportedProtocols,
    List<String>? androidVpnApps,
    bool? androidAutoSleepTunnel,
  }) =>
      Settings(
        rovsSettings: rovsSettings ?? this.rovsSettings,
        peer: peer ?? this.peer,
        vkHashes: vkHashes ?? this.vkHashes,
        vkJsToken: vkJsToken ?? this.vkJsToken,
        deviceId: deviceId ?? this.deviceId,
        workers: workers ?? this.workers,
        autoWorkers: autoWorkers ?? this.autoWorkers,
        autoApiWorkers: autoApiWorkers ?? this.autoApiWorkers,
        password: password ?? this.password,
        obfs: obfs ?? this.obfs,
        fingerprint: fingerprint ?? this.fingerprint,
        clientIds: clientIds ?? this.clientIds,
        authMode: authMode ?? this.authMode,
        externalHashesUrl: externalHashesUrl ?? this.externalHashesUrl,
        turnTransport: turnTransport ?? this.turnTransport,
        turnHost: turnHost ?? this.turnHost,
        turnPort: turnPort ?? this.turnPort,
        captchaMode: captchaMode ?? this.captchaMode,
        vkAuthMode: vkAuthMode ?? this.vkAuthMode,
        allowHashRedistribution:
            allowHashRedistribution ?? this.allowHashRedistribution,
        validateVkHashes: validateVkHashes ?? this.validateVkHashes,
        totsWorkers: totsWorkers ?? this.totsWorkers,
        totsMtu: totsMtu ?? this.totsMtu,
        totsRelayOnly: totsRelayOnly ?? this.totsRelayOnly,
        totsVkEnabled: totsVkEnabled ?? this.totsVkEnabled,
        totsJazzEnabled: totsJazzEnabled ?? this.totsJazzEnabled,
        totsYaDocsEnabled: totsYaDocsEnabled ?? this.totsYaDocsEnabled,
        totsMailDocsEnabled: totsMailDocsEnabled ?? this.totsMailDocsEnabled,
        totsCupsEnabled: totsCupsEnabled ?? this.totsCupsEnabled,
        totsWbChatEnabled: totsWbChatEnabled ?? this.totsWbChatEnabled,
        totsMaxEnabled: totsMaxEnabled ?? this.totsMaxEnabled,
        totsVkPercent: totsVkPercent ?? this.totsVkPercent,
        totsJazzPercent: totsJazzPercent ?? this.totsJazzPercent,
        totsYaDocsPercent: totsYaDocsPercent ?? this.totsYaDocsPercent,
        totsMailDocsPercent: totsMailDocsPercent ?? this.totsMailDocsPercent,
        totsCupsPercent: totsCupsPercent ?? this.totsCupsPercent,
        totsWbChatPercent: totsWbChatPercent ?? this.totsWbChatPercent,
        totsMaxPercent: totsMaxPercent ?? this.totsMaxPercent,
        totsVkAuthMode: totsVkAuthMode ?? this.totsVkAuthMode,
        totsVkCallLinks: totsVkCallLinks ?? this.totsVkCallLinks,
        totsVkWorkspaceEnabled: totsVkWorkspaceEnabled ?? this.totsVkWorkspaceEnabled,
        totsVkWorkspacePercent: totsVkWorkspacePercent ?? this.totsVkWorkspacePercent,
        totsDionEnabled: totsDionEnabled ?? this.totsDionEnabled,
        totsDionPercent: totsDionPercent ?? this.totsDionPercent,
        totsDionUseSrtp: totsDionUseSrtp ?? this.totsDionUseSrtp,
        totsDionCustomTurn: totsDionCustomTurn ?? this.totsDionCustomTurn,
        totsJazzRoomName: totsJazzRoomName ?? this.totsJazzRoomName,
        totsJazzRandomName: totsJazzRandomName ?? this.totsJazzRandomName,
        totsJazzData: totsJazzData ?? this.totsJazzData,
        totsYaDocsData: totsYaDocsData ?? this.totsYaDocsData,
        totsMailDocsData: totsMailDocsData ?? this.totsMailDocsData,
        totsCupsData: totsCupsData ?? this.totsCupsData,
        wdttWorkers: wdttWorkers ?? this.wdttWorkers,
        wdttObfs: wdttObfs ?? this.wdttObfs,
        wdttVkAuthMode: wdttVkAuthMode ?? this.wdttVkAuthMode,
        wdttLocalPort: wdttLocalPort ?? this.wdttLocalPort,
        wdttDeviceId: wdttDeviceId ?? this.wdttDeviceId,
        mrttWorkers: mrttWorkers ?? this.mrttWorkers,
        mrttObfs: mrttObfs ?? this.mrttObfs,
        mrttTurnTransport: mrttTurnTransport ?? this.mrttTurnTransport,
        mrttGoDns: mrttGoDns ?? this.mrttGoDns,
        mrttCaptchaMode: mrttCaptchaMode ?? this.mrttCaptchaMode,
        mrttDeviceId: mrttDeviceId ?? this.mrttDeviceId,
        mrttNotls: mrttNotls ?? this.mrttNotls,
        mrttNativeSrtp: mrttNativeSrtp ?? this.mrttNativeSrtp,
        mrttTurnHosts: mrttTurnHosts ?? this.mrttTurnHosts,
        mrttMaxEnabled: mrttMaxEnabled ?? this.mrttMaxEnabled,
        mrttBindingProvider: mrttBindingProvider ?? this.mrttBindingProvider,
        enableSmartTunnel: enableSmartTunnel ?? this.enableSmartTunnel,
        showCoreLogs: showCoreLogs ?? this.showCoreLogs,
        shareVpn: shareVpn ?? this.shareVpn,
        desktopSocks5Mode: desktopSocks5Mode ?? this.desktopSocks5Mode,
        previewUpdates: previewUpdates ?? this.previewUpdates,
        ipRoutingMode: ipRoutingMode ?? this.ipRoutingMode,
        ipRoutingIps: ipRoutingIps ?? this.ipRoutingIps,
        iosRoutingDomains: iosRoutingDomains ?? this.iosRoutingDomains,
        androidAppRoutingMode: androidAppRoutingMode ?? this.androidAppRoutingMode,
        dnsProfiles: dnsProfiles ?? this.dnsProfiles,
        dnsSupportedTypes: dnsSupportedTypes ?? this.dnsSupportedTypes,
        dnsSupportedProtocols: dnsSupportedProtocols ?? this.dnsSupportedProtocols,
        androidVpnApps: androidVpnApps ?? this.androidVpnApps,
        androidAutoSleepTunnel:
            androidAutoSleepTunnel ?? this.androidAutoSleepTunnel,
      );
}
