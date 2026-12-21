// SPDX-License-Identifier: Apache-2.0

const dnsTypeNames = {
  'dns': 'Обычный DNS',
  'doh': {
    'Cloudflare': 'https://cloudflare-dns.com/dns-query|1.1.1.1',
    'Google': 'https://dns.google/dns-query|8.8.8.8',
    'Яндекс': 'https://common.dot.dns.yandex.net/dns-query|77.88.8.8',
    'Quad9': 'https://dns.quad9.net/dns-query|9.9.9.9',
    'AdGuard (без фильтрации)':
        'https://unfiltered.adguard-dns.com/dns-query|94.140.14.140',
  },
  'dot': {
    'Google': 'tls://dns.google|8.8.8.8',
    'Cloudflare': 'tls://one.one.one.one|1.1.1.1',
    'Яндекс': 'tls://common.dot.dns.yandex.net|77.88.8.8',
    'Quad9': 'tls://dns.quad9.net|9.9.9.9',
    'AdGuard (без фильтрации)':
        'tls://unfiltered.adguard-dns.com|94.140.14.140',
  },
  'doq': {
    'AdGuard (без фильтрации)':
        'quic://unfiltered.adguard-dns.com|94.140.14.140',
    'AdGuard (с фильтрацией)': 'quic://dns.adguard-dns.com|94.140.14.14',
  },
};

const dnsPresets = {
  'dns': {
    'Яндекс': '77.88.8.8',
    'Google': '8.8.8.8',
    'Cloudflare': '1.1.1.1',
    'Quad9': '9.9.9.9',
    'AdGuard (без фильтрации)': '94.140.14.140',
  },
  'doh': {'Cloudflare': 'https://cloudflare-dns.com/dns-query|1.1.1.1'},
  'dot': {'Google': 'tls://dns.google|8.8.8.8'},
  'doq': {
    'AdGuard (без фильтрации)':
        'quic://unfiltered.adguard-dns.com|94.140.14.140',
  },
};

String defaultDnsAddress(String type) => dnsPresets[type]?.values.first ?? '';

String? validateDnsAddress(String type, String input) {
  final address = input.trim();
  if (address.length > 512) return 'Слишком длинный адрес DNS';
  if (type == 'auto') return address.isEmpty ? null : 'Авто не требует адреса';
  if (type == 'dns') {
    final parts = address.split('.');
    if (parts.length == 4 &&
        !{'0.0.0.0', '255.255.255.255'}.contains(address) &&
        parts.first != '127' &&
        ((int.tryParse(parts.first) ?? 255) < 224 ||
            (int.tryParse(parts.first) ?? 255) > 239) &&
        parts.every((p) {
          final n = int.tryParse(p);
          return n != null && n >= 0 && n <= 255 && n.toString() == p;
        }))
      return null;
    return 'Введите IPv4-адрес DNS-сервера';
  }

  final scheme = const {'doh': 'https', 'dot': 'tls', 'doq': 'quic'}[type];
  final segments = address.split('|');
  if (segments.length > 2 ||
      (segments.length == 2 &&
          validateDnsAddress('dns', segments.last) != null)) {
    return 'После | укажите IPv4-адрес DNS-сервера';
  }
  final parsed = Uri.tryParse(segments.first);
  if (scheme == null ||
      parsed == null ||
      parsed.scheme != scheme ||
      !parsed.hasAuthority ||
      parsed.host.isEmpty ||
      address.contains('@') ||
      parsed.hasFragment ||
      parsed.hasQuery ||
      !parsed.host.contains('.') ||
      validateDnsAddress('dns', parsed.host) == null ||
      RegExp(r'\s').hasMatch(address) ||
      (parsed.hasPort && (parsed.port < 1 || parsed.port > 65535))) {
    return 'Введите адрес в формате $scheme://…';
  }
  if (type == 'doh'
      ? parsed.path.length <= 1
      : (parsed.path.isNotEmpty && parsed.path != '/') || parsed.hasQuery) {
    return type == 'doh'
        ? 'Укажите путь DoH, например /dns-query'
        : 'Для этого типа нужен адрес сервера без пути и параметров';
  }
  return null;
}
