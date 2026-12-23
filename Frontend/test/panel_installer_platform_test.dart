import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../lib/api/server_ssh_install.dart';

void main() {
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  test('panel installer is supported only on shipped native platforms', () {
    for (final platform in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = platform;
      expect(
        supportsPanelInstaller,
        const {
          TargetPlatform.android,
          TargetPlatform.linux,
          TargetPlatform.macOS,
          TargetPlatform.windows,
        }.contains(platform),
        reason: platform.name,
      );
    }
  });

  test('iOS refuses panel provisioning before any SSH connection', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await expectLater(
      installServerOverSsh(
        protocol: SshServerProtocol.panel,
        host: 'invalid',
        port: 0,
        username: '',
        password: '',
        privateKey: null,
        passphrase: null,
        sudoPassword: '',
        verifyHost: (_, _) async => throw StateError('Unexpected SSH'),
        onProgress: (_, _) => throw StateError('Unexpected progress'),
      ),
      throwsA(isA<UnsupportedError>()),
    );
  });
}
