import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/models/dns_profile.dart';
import 'package:lalune/models/settings.dart';

void main() {
  test('DNS presets, explicit transport and optional IPv4 bootstrap', () {
    for (final type in dnsTypeNames.keys) {
      expect(validateDnsAddress(type, defaultDnsAddress(type)), isNull);
    }
    expect(validateDnsAddress('dns', '77.88.8.8'), isNull);
    expect(validateDnsAddress('dns', '777.88.8.8'), isNotNull);
    expect(
      validateDnsAddress('doh', 'http://example.org/dns-query'),
      isNotNull,
    );
    expect(
      validateDnsAddress('doh', 'https://example.org/dns-query|1.1.1.1'),
      isNull,
    );
    expect(validateDnsAddress('dot', 'tls://example.org|unknown'), isNotNull);
    expect(validateDnsAddress('doq', 'quic://name:70000'), isNotNull);
    final quad9 = dnsPresets['doq']!['Quad9']!;
    expect(quad9, 'quic://dns.quad9.net|9.9.9.9');
    expect(validateDnsAddress('doq', quad9), isNull);
    expect(
      defaultDnsAddress('doq'),
      'quic://unfiltered.adguard-dns.com|94.140.14.140',
    );
    expect(validateDnsAddress('auto', '9.9.9.9'), isNotNull);
  });

  test('per-config entries survive copy and RoVS settings projection', () {
    final settings = Settings.fromJson({
      'dns_supported_types': ['dns'],
      'dns_supported_protocols': ['RoVS'],
      'dns_profiles': {
        '10': {'dns_type': 'dns', 'dns_address': '1.1.1.1'},
        '21': {'dns_type': 'dns', 'dns_address': '8.8.8.8'},
      },
    });
    final updated = settings
        .forRovs()
        .copyWith(workers: 12)
        .storeRovsView(settings);
    expect(updated.dnsSupportedTypes, ['dns']);
    expect(updated.dnsSupportedProtocols, ['RoVS']);
    expect(updated.toJson()['dns_profiles'], settings.dnsProfiles);
  });
}
