// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

import '../models/subscription.dart';
import '../models/soar_config.dart';

class DetectedConfigInput {
  final String protocol;
  final String payload;
  final bool isSubscription;

  const DetectedConfigInput({
    required this.protocol,
    required this.payload,
    required this.isSubscription,
  });
}

/// Detects a scanned/imported payload without trusting a manually selected
/// protocol. HTTP(S)/data: payloads are subscriptions; VPN links are detected
/// from a known scheme and from the optional caption used by LaLune backends
/// (`csqttr:csqtt://…`, `CSQTT 2.5.1: csqtt://…`).
DetectedConfigInput? detectConfigInput(String raw) {
  var input = raw.trim();
  if (input.toLowerCase().startsWith('lalune://')) {
    if (input.length > 65536) return null;
    final payload = input.substring('lalune://'.length);
    if (!RegExp(r'^[A-Za-z0-9_-]+={0,2}$').hasMatch(payload)) return null;
    try {
      input =
          utf8.decode(base64Url.decode(base64Url.normalize(payload))).trim();
    } on FormatException {
      return null;
    }
    if (input.contains(RegExp(r'[\r\n]')) ||
        !RegExp(
          r'^(rovs|csqttr|csqtt|tots|jorey|soar|wdtt|mrtt)://',
          caseSensitive: false,
        ).hasMatch(input)) {
      return null;
    }
  }
  if (input.isEmpty) return null;

  if (looksLikeSubscription(input)) {
    return DetectedConfigInput(
      protocol: 'LaLuneSUB',
      payload: stripSubscriptionPrefix(input),
      isSubscription: true,
    );
  }

  final lower = input.toLowerCase();
  const schemes = <String>[
    'rovs://',
    'jorey://',
    'soar://',
    'csqttr://',
    'csqtt://',
    'tots://',
    r'tots\://',
    'wdtt://',
    'mrtt://',
  ];
  int? schemeIndex;
  String? scheme;
  for (final candidate in schemes) {
    final index = lower.indexOf(candidate);
    if (index >= 0 && (schemeIndex == null || index < schemeIndex)) {
      schemeIndex = index;
      scheme = candidate;
    }
  }
  if (schemeIndex == null || scheme == null) return null;

  final label = input
      .substring(0, schemeIndex)
      .trim()
      .replaceFirst(RegExp(r':\s*$'), '')
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'\s+'), ' ');
  final uri = input.substring(schemeIndex).split('\n').first.trim();

  if (scheme == 'soar://') {
    try {
      return DetectedConfigInput(
        protocol: 'Soar',
        payload: SoarConfig.parse(uri).toLink(),
        isSubscription: false,
      );
    } on SubscriptionFormatException {
      return null;
    }
  }

  String protocol;
  switch (label) {
    case 'rovs':
      protocol = 'RoVS';
      break;
    case 'csqttr':
    case 'csqttr 2.5.2':
      protocol = 'CSQTTR';
      break;
    case 'csqtt 2.5.1':
      protocol = 'CSQTT 2.5.1';
      break;
    case 'csqtt 2.1.9':
      protocol = 'CSQTT 2.1.9';
      break;
    case 'tots':
      protocol = 'ToTS';
      break;
    case 'wdttor':
    case 'wdttor (wdtt)':
    case 'wdtt':
      protocol = 'WDTToR';
      break;
    case 'mrtt':
      protocol = 'MRTT';
      break;
    default:
      if (scheme == 'rovs://') {
        protocol = 'RoVS';
      } else if (scheme == 'jorey://') {
        protocol = 'Jorey';
      } else if (scheme == 'csqttr://') {
        protocol = 'CSQTTR';
      } else if (scheme == 'tots://' || scheme == r'tots\://') {
        protocol = 'ToTS';
      } else if (scheme == 'wdtt://') {
        protocol = 'WDTToR';
      } else if (scheme == 'mrtt://') {
        protocol = 'MRTT';
      } else {
        // A plain connect?... link is the legacy 2.1.9 format. Opaque csqtt
        // payloads are handled by the 2.5.1 parser/core in the backends.
        final afterScheme = uri.substring('csqtt://'.length);
        protocol =
            afterScheme.toLowerCase().startsWith('connect?')
                ? 'CSQTT 2.1.9'
                : 'CSQTT 2.5.1';
      }
  }

  if (scheme == 'jorey://' && !validJoreyConfig(uri.substring(scheme.length))) {
    return null;
  }

  final payload = switch (scheme) {
    'csqttr://' => 'csqtt://${uri.substring(scheme.length)}',
    r'tots\://' => 'tots://${uri.substring(scheme.length)}',
    _ => uri,
  };
  return DetectedConfigInput(
    protocol: protocol,
    payload: payload,
    isSubscription: false,
  );
}

bool validJoreyConfig(String payload) {
  try {
    final config = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(payload))),
    );
    return config is Map<String, dynamic> &&
        config['version'] == 1 &&
        ['wss', 'https', 'tlsName', 'seed', 'caPem'].every(
          (key) => config[key] is String && (config[key] as String).isNotEmpty,
        ) &&
        config['psk'] is String &&
        RegExp(r'^[A-Fa-f0-9]{64}$').hasMatch(config['psk'] as String);
  } on FormatException {
    return false;
  }
}
