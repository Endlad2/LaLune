// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

import 'subscription.dart';

const _invalidProfile = SubscriptionFormatException('Некорректный конфиг Soar');
const _invalidSubscription = SubscriptionFormatException(
  'Некорректная DNS-ссылка подписки',
);

Object? _decodePayload(String value) {
  if (value.isEmpty ||
      value.length > 16384 ||
      !RegExp(r'^[A-Za-z0-9+/_-]+={0,2}$').hasMatch(value)) {
    throw const FormatException('invalid payload');
  }
  return jsonDecode(utf8.decode(base64.decode(base64.normalize(value))));
}

class SoarConfig {
  final String zone;
  final String pubkey;
  final List<String> resolvers;

  SoarConfig._(this.zone, this.pubkey, List<String> resolvers)
    : resolvers = List.unmodifiable(resolvers);

  factory SoarConfig.parse(Object? raw) {
    try {
      final Object? value;
      if (raw is String && raw.toLowerCase().startsWith('soar://')) {
        value = _decodePayload(raw.substring('soar://'.length));
      } else {
        value = raw;
      }
      if (value is! Map<String, dynamic> ||
          value.keys.any(
            (key) => !{'zone', 'pubkey', 'resolvers'}.contains(key),
          )) {
        throw _invalidProfile;
      }
      final zone = value['zone'];
      final pubkey = value['pubkey'];
      final resolvers = value['resolvers'];
      if (zone is! String ||
          zone.isEmpty ||
          zone.length > 254 ||
          !RegExp(
            r'^(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.?$',
          ).hasMatch(zone) ||
          pubkey is! String ||
          !RegExp(r'^[A-Za-z0-9+/_-]{43}=?$').hasMatch(pubkey) ||
          base64.decode(base64.normalize(pubkey)).length != 32 ||
          resolvers is! List ||
          resolvers.isEmpty ||
          resolvers.length > 16 ||
          resolvers.any(
            (resolver) =>
                resolver is! String ||
                !RegExp(r'^[0-9A-Fa-f.:[\]]{1,55}$').hasMatch(resolver),
          )) {
        throw _invalidProfile;
      }
      return SoarConfig._(
        zone,
        base64.encode(base64.decode(base64.normalize(pubkey))),
        resolvers.cast<String>(),
      );
    } on FormatException {
      throw _invalidProfile;
    }
  }

  Map<String, dynamic> toJson() => {
    'zone': zone,
    'pubkey': pubkey,
    'resolvers': resolvers,
  };

  String toLink() =>
      'soar://${base64Url.encode(utf8.encode(jsonEncode(toJson()))).replaceAll('=', '')}';
}

class SoarSubscription {
  final Uri url;
  final SoarConfig config;

  const SoarSubscription._(this.url, this.config);

  static bool matches(String input) =>
      stripSubscriptionPrefix(input).toLowerCase().startsWith('dns://');

  factory SoarSubscription.parse(String input) {
    try {
      final source = stripSubscriptionPrefix(input);
      if (!matches(source)) throw _invalidSubscription;
      final data = _decodePayload(source.substring('dns://'.length));
      if (data is! Map<String, dynamic> || data['sub_url'] is! String) {
        throw _invalidSubscription;
      }
      final rawUrl = data['sub_url'] as String;
      final url = Uri.tryParse(rawUrl);
      if (url == null ||
          (url.scheme != 'https' && url.scheme != 'http') ||
          url.host.isEmpty ||
          rawUrl.length > 4096 ||
          RegExp(r'[\x00-\x20\x7f]').hasMatch(rawUrl) ||
          url.authority.contains('@') ||
          url.hasFragment ||
          url.port < 1 ||
          url.port > 65535) {
        throw _invalidSubscription;
      }
      return SoarSubscription._(url, SoarConfig.parse(data['config']));
    } on FormatException {
      throw _invalidSubscription;
    }
  }
}
