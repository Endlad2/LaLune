// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/widgets/binding_import_export.dart';
import 'package:lalune/widgets/max_binding_actions.dart';

void main() {
  test('binding QR accepts the exported Base64 and raw JSON', () {
    final bindings = {
      'rawline_accounts': 1,
      'vk': [
        {'token': 'example-token', 'user': 'Тест'},
      ],
      'max': [
        {'group': '-123'},
      ],
    };
    final json = jsonEncode(bindings);

    expect(decodeBindingQr(base64Encode(utf8.encode(json))), bindings);
    expect(decodeBindingQr('  $json  '), bindings);
  });

  test('binding QR rejects unrelated or malformed payloads', () {
    for (final payload in [
      'lalune://example',
      '{',
      '{"vk":"token"}',
      '{"rawline_accounts":1}',
      base64Encode([255]),
    ]) {
      expect(decodeBindingQr(payload), isNull, reason: payload);
    }
  });

  test(
    'imported MAX groups use the same validated format as stored groups',
    () {
      expect(MaxBinding.isGroupId('-123'), isTrue);
      expect(MaxBinding.isGroupId('123'), isFalse);
      expect(MaxBinding.isGroupId('-123/other'), isFalse);
    },
  );

  test('binding success message lists VK, MAX and WB', () {
    expect(
      bindingSuccessMessage({
        'vk': {'bound': true},
        'wb': {'bound': true},
      }),
      'Привязано: ВК, ВБ',
    );
    expect(
      bindingSuccessMessage({
        'vk': {'bound': true},
        'max': {'bound': true},
        'wb': {'bound': false},
      }),
      'Привязано: ВК, MAX',
    );
  });
}
