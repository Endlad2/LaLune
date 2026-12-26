import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/utils/routing_rules.dart';

void main() {
  test('writes sections and application names for the other clients', () {
    final text = RoutingRulesCodec.encode(
      ipMode: 'whitelist',
      ips: ['203.0.113.8', '198.51.100.0/24'],
      domains: ['example.com'],
      appMode: 'blacklist',
      appNames: ['Steam', 'Max'],
    );
    final parsed = RoutingRulesCodec.decode(text);
    expect(parsed.ipMode, 'whitelist');
    expect(parsed.ips, ['203.0.113.8', '198.51.100.0/24']);
    expect(parsed.domains, ['example.com']);
    expect(parsed.appMode, 'blacklist');
    expect(parsed.apps, ['Steam', 'Max']);
  });

  test('reads the active list and ignores the inactive one', () {
    final parsed = RoutingRulesCodec.decode('''
    {
      "version": 3,
      "apps": {
        "active_mode": "whitelist",
        "blacklist": ["old"],
        "whitelist": ["Steam", "Max"]
      },
      "ips": {
        "active_mode": "blacklist",
        "blacklist": ["192.0.2.1"],
        "whitelist": ["192.0.2.2"]
      }
    }
    ''');
    expect(parsed.appMode, 'whitelist');
    expect(parsed.apps, ['Steam', 'Max']);
    expect(parsed.ipMode, 'blacklist');
    expect(parsed.ips, ['192.0.2.1']);
    expect(parsed.domains, isNull);
  });

  test('a missing apps section is ignored, and malformed files are refused', () {
    final parsed = RoutingRulesCodec.decode(
      '{"version": 3, "ips": {"active_mode": "blacklist", "blacklist": []}}',
    );
    expect(parsed.apps, isNull);
    expect(parsed.ips, isEmpty);
    expect(() => RoutingRulesCodec.decode(''), throwsFormatException);
    expect(() => RoutingRulesCodec.decode('[]'), throwsFormatException);
    expect(
      () => RoutingRulesCodec.decode('{"ips": {"blacklist": "oops"}}'),
      throwsFormatException,
    );
  });
}
