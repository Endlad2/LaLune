import 'package:flutter_test/flutter_test.dart';
import '../lib/models/settings.dart';
import '../lib/utils/config_input.dart';

void main() {
  test('RoVS settings remain isolated from CSQTTR', () {
    final original = Settings(workers: 9, authMode: 'autoVk');
    final edited = original.forRovs().copyWith(
      workers: 30, authMode: 'vkWorkspace',
    );
    final stored = edited.storeRovsView(original);
    expect(stored.workers, 9);
    expect(stored.authMode, 'autoVk');
    expect(stored.forRovs().workers, 30);
    expect(stored.forRovs().authMode, 'vkWorkspace');
    expect(Settings.fromJson(stored.toJson()).forRovs().workers, 30);
  });
  test('iOS domain allowlist is kept apart from the main profile', () {
    final original = Settings(iosRoutingDomains: 'direct.example');
    final changed = original.forRovs().copyWith(
      iosRoutingDomains: 'work.example',
      ipRoutingMode: 'whitelist',
    );
    final decoded = Settings.fromJson(changed.storeRovsView(original).toJson());
    expect(decoded.iosRoutingDomains, 'direct.example');
    expect(decoded.forRovs().iosRoutingDomains, 'work.example');
    expect(decoded.forRovs().ipRoutingMode, 'whitelist');
  });
  test('RoVS URI retains its protocol', () {
    expect(detectConfigInput('rovs://connect?peer=example.test')?.protocol, 'RoVS');
  });
}
