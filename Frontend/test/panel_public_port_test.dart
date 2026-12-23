import 'package:flutter_test/flutter_test.dart';
import '../lib/api/panel_public_port.dart';

void main() {
  test('public HTTPS port accepts valid non-ACME ports', () {
    for (final port in [1, 443, 8443, 65535]) {
      expect(validPanelPublicPort(port), isTrue);
    }
    for (final port in [-1, 0, 80, 65536]) {
      expect(validPanelPublicPort(port), isFalse);
    }
  });
}
