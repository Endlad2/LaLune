import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/state/openwrt_installer.dart';

/// Выбирает из скрипта функцию `lalune_abi` и приводит её к виду, не зависящему
/// от отступов и комментариев.
String _abiFunction(String script) {
  final lines = script.replaceAll('\r\n', '\n').split('\n');
  final start = lines.indexWhere((l) => l.startsWith('lalune_abi()'));
  expect(start, greaterThanOrEqualTo(0), reason: 'lalune_abi() not found');
  final body = <String>[];
  for (var i = start; i < lines.length; i++) {
    body.add(lines[i]);
    if (lines[i] == '}') break;
  }
  return body
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty && !l.startsWith('#'))
      .join('\n');
}

void main() {
  test('recognizes shell probe markers and rejects router CLI escapes', () {
    expect(OpenWrtInstaller.routerEnvironment('\x1b[K\r\n(config)>'), isNull);
    expect(OpenWrtInstaller.routerEnvironment('echo LALUNE_OPENWRT'), isNull);
    expect(
      OpenWrtInstaller.routerEnvironment('LALUNE_OPENWRT\n'),
      'LALUNE_OPENWRT',
    );
    expect(
      OpenWrtInstaller.routerEnvironment('LALUNE_ENTWARE\n'),
      'LALUNE_ENTWARE',
    );
    expect(
      OpenWrtInstaller.routerEnvironment('LALUNE_KEENETIC_NO_ENTWARE\n'),
      'LALUNE_KEENETIC_NO_ENTWARE',
    );
  });

  test('Keenetic uses the selected release and requires Entware', () {
    const url =
        'https://github.com/mikhail384/LaLune1/releases/download/1.1.22-de879b6';
    final script = OpenWrtInstaller.installScript(keenetic: true, baseUrl: url);
    expect(script, contains('IS_KEENETIC=1'));
    expect(script, contains('BACKEND_BASE="$url"'));
    expect(script, contains('[ ! -x /opt/bin/opkg ]'));
    expect(script, contains('/opt/etc/init.d/S99lalune'));
    expect(OpenWrtInstaller.installScript(), contains('IS_KEENETIC=0'));
  });
  final shell = File('../Installer/openwrt.sh');

  test('in-app installer script has no unresolved placeholders', () {
    final script = OpenWrtInstaller.installScript();
    expect(script, isNot(contains('__BACKEND_BASE__')));
    expect(script, contains(OpenWrtInstaller.backendBaseUrl));
    expect(script, contains('lalune-openwrt-backend-\$abi'));
  });

  test('installer uses native nftables NAT and installs the LuCI API panel', () {
    final script = OpenWrtInstaller.installScript();
    expect(script, contains('install_packages firewall4 rpcd luci-light'));
    expect(script, contains('luci-app-lalune.tar.gz'));
    expect(script, contains('/usr/libexec/rpcd/lalune'));
    expect(script, contains("nft -f -"));
    expect(script, isNot(contains('iptables -t nat -A LALUNE_NAT')));
  });

  test('in-app lalune_abi matches Installer/openwrt.sh', () {
    expect(shell.existsSync(), isTrue, reason: 'run tests from Frontend/');
    expect(
      _abiFunction(OpenWrtInstaller.installScript()),
      _abiFunction(shell.readAsStringSync()),
    );
  });

  test('every supported OpenWrt architecture family is mapped', () {
    final fn = _abiFunction(OpenWrtInstaller.installScript());
    for (final family in [
      'aarch64_*',
      'x86_64',
      'i386_*',
      'mipsel_*',
      'mips_*',
      'arm_cortex-a7*',
      'arm_*',
    ]) {
      expect(fn, contains(family), reason: family);
    }
  });
}
