// Configured addresses are not evidence that a service is listening.
String configuredPorts(String protocol, Map<String, dynamic> saved) {
  final entries = <String>[];
  final api = Uri.tryParse(saved['url']?.toString() ?? '');
  if (api != null && api.hasAuthority &&
      (api.scheme == 'http' || api.scheme == 'https')) {
    try {
      entries.add('API: ${api.port}');
    } on FormatException {
      // Invalid legacy settings are editable but not shown as valid ports.
    }
  }
  if (protocol == 'RoVS' || protocol == 'CSQTTR') {
    final port = int.tryParse(saved['port']?.toString() ?? '');
    if (port != null && port > 0 && port <= 65535) {
      entries.add('Клиенты: $port');
    }
  }
  if (protocol == 'Jorey') {
    for (final entry in {'wss': 'WSS', 'https': 'HTTPS'}.entries) {
      try {
        final uri = Uri.tryParse('https://${saved[entry.key] ?? ''}');
        if (uri != null && uri.hasPort && uri.port > 0 && uri.port <= 65535) {
          entries.add('${entry.value}: ${uri.port}');
        }
      } on FormatException {
        // Invalid legacy settings are not advertised as valid ports.
      }
    }
  }
  return entries.join(' · ');
}

