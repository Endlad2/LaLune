// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

/// Sections read from a `.lalune-rules` file. A null section was not present
/// and must leave the current settings untouched.
class RoutingRulesImport {
  final String? ipMode;
  final List<String>? ips;
  final String? domainMode;
  final List<String>? domains;
  final String? appMode;
  final List<String>? apps;

  const RoutingRulesImport({
    this.ipMode,
    this.ips,
    this.domainMode,
    this.domains,
    this.appMode,
    this.apps,
  });

  bool get isEmpty =>
      ipMode == null &&
      ips == null &&
      domainMode == null &&
      domains == null &&
      appMode == null &&
      apps == null;
}

/// JSON format shared with the other LaLune clients. Sections use the same
/// shape as the CSQTT routing rules file, so one file can travel between
/// Android, iOS and desktop. Application entries are human-readable names;
/// each client resolves them to its own native identifiers.
class RoutingRulesCodec {
  static const int version = 3;

  static String encode({
    required String ipMode,
    required List<String> ips,
    required List<String> domains,
    required String appMode,
    required List<String> appNames,
    bool includeApps = true,
  }) {
    String normalizeMode(String value) =>
        value == 'whitelist' ? 'whitelist' : 'blacklist';

    List<String> clean(Iterable<String> values) {
      final result = <String>[];
      final seen = <String>{};
      for (final raw in values) {
        final value = raw.trim();
        if (value.isEmpty || !seen.add(value)) continue;
        result.add(value);
      }
      return result;
    }

    Map<String, dynamic> section(
      String mode,
      Iterable<String> values, {
      bool includeMode = true,
    }) {
      final white = mode == 'whitelist';
      final list = clean(values);
      return {
        if (includeMode) 'is_whitelist': white,
        if (includeMode) 'active_mode': mode,
        'blacklist': white ? <String>[] : list,
        'whitelist': white ? list : <String>[],
      };
    }

    final root = <String, dynamic>{'version': version};
    final mode = normalizeMode(ipMode);
    root['ips'] = section(mode, ips);
    root['domains'] = section(mode, domains);
    if (includeApps) {
      root['apps'] = section(normalizeMode(appMode), appNames);
    }
    return const JsonEncoder.withIndent('  ').convert(root);
  }

  static RoutingRulesImport decode(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Файл пуст');
    }
    if (trimmed.length > 1024 * 1024) {
      throw const FormatException('Файл слишком большой');
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      throw const FormatException('Повреждённый JSON: правила не импортированы');
    }
    if (decoded is! Map) {
      throw const FormatException('Ожидался JSON-объект с правилами');
    }
    final root = Map<String, dynamic>.from(decoded);

    String? modeOf(Map<String, dynamic> section) {
      final active = section['active_mode'];
      if (active == 'whitelist') return 'whitelist';
      if (active == 'blacklist') return 'blacklist';
      final white = section['is_whitelist'];
      if (white is bool) return white ? 'whitelist' : 'blacklist';
      if (white == 'true') return 'whitelist';
      if (white == 'false') return 'blacklist';
      if (active != null || white != null) {
        throw const FormatException('Некорректный режим в разделе правил');
      }
      return null;
    }

    List<String>? stringsOf(Map<String, dynamic> section, String key) {
      if (!section.containsKey(key)) return null;
      final value = section[key];
      if (value is! List) {
        throw FormatException('Раздел «$key» повреждён');
      }
      final result = <String>[];
      final seen = <String>{};
      for (final item in value) {
        if (item is! String) {
          throw FormatException('Раздел «$key» повреждён');
        }
        final entry = item.trim();
        if (entry.isNotEmpty && seen.add(entry)) result.add(entry);
      }
      return result;
    }

    ({String? mode, List<String>? list}) readSection(
      String name, {
      String? flatKey,
    }) {
      if (!root.containsKey(name)) return (mode: null, list: null);
      final raw = root[name];
      if (raw is! Map) {
        throw FormatException('Раздел «$name» повреждён');
      }
      final section = Map<String, dynamic>.from(raw);
      final mode = modeOf(section);
      final white = mode == 'whitelist';
      var list = stringsOf(section, white ? 'whitelist' : 'blacklist');
      if (flatKey != null && (list == null || list.isEmpty)) {
        final flat = stringsOf(section, flatKey);
        if (flat != null && flat.isNotEmpty) list = flat;
      }
      return (mode: mode, list: list ?? <String>[]);
    }

    final ips = readSection('ips', flatKey: 'direct_ips');
    final domains = readSection('domains', flatKey: 'direct_domains');
    final apps = readSection('apps');

    final result = RoutingRulesImport(
      ipMode: ips.mode,
      ips: ips.list,
      domainMode: domains.mode,
      domains: domains.list,
      appMode: apps.mode,
      apps: apps.list,
    );
    if (result.isEmpty) {
      throw const FormatException('В файле нет подходящих данных');
    }
    return result;
  }
}
