// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/io_client.dart';
import 'package:socks5_proxy/socks_client.dart';

import '../models/soar_config.dart';
import '../models/subscription.dart';
import 'api_client.dart';

const _channel = MethodChannel('lalune/soar');

Future<String> fetchSoarSubscription(
  SoarSubscription subscription,
  ApiClient api,
) async {
  if (kIsWeb) {
    throw const SubscriptionFormatException(
      'DNS-подписка доступна только в приложении LaLune',
    );
  }
  try {
    if (!Platform.isAndroid && !Platform.isIOS) {
      // The desktop runtime is always local; don't forward the imported config
      // or subscription URL to an OpenWrt router selected in the UI.
      final response = await api.postJson(
        '/subscriptions/soar',
        {
          'config': subscription.config.toJson(),
          'url': subscription.url.toString(),
        },
        timeout: const Duration(seconds: 45),
        localOnly: true,
      );
      final raw = response['text'];
      if (raw is! String) {
        throw const SubscriptionFormatException('Пустой ответ подписки Soar');
      }
      return decodeSubscriptionBody(raw);
    }
    final port = await _channel.invokeMethod<int>('startSocks', {
      'config': jsonEncode(subscription.config.toJson()),
    });
    if (port == null || port <= 0 || port > 65535) {
      throw const SubscriptionFormatException('Не удалось запустить Soar');
    }
    try {
      return await fetchViaSoarSocks(subscription.url, port);
    } finally {
      try {
        await _channel.invokeMethod<void>('stopSocks', {'port': port});
      } on PlatformException {
        // The native service also bounds the lifetime of import listeners.
      }
    }
  } on SubscriptionFormatException {
    rethrow;
  } catch (_) {
    // Don't include a URL, config, or underlying network error in the UI.
    throw const SubscriptionFormatException(
      'Не удалось получить подписку через Soar',
    );
  }
}

/// Resolves the HTTP destination at the far end of SOCKS, never on this client.
/// Normal TLS verification remains enabled; there is no direct network fallback.
Future<String> fetchViaSoarSocks(Uri uri, int port) async {
  final inner = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..findProxy = (_) => 'DIRECT';
  inner.connectionFactory = (uri, _, _) async {
    final socket = await SocksTCPClient.connect(
      [ProxySettings(InternetAddress.loopbackIPv4, port)],
      InternetAddress.tryParse(uri.host) ??
          InternetAddress(uri.host, type: InternetAddressType.unix),
      uri.port,
    );
    final Future<Socket> connected = uri.scheme == 'https'
        ? socket.secure(uri.host)
        : Future.value(socket);
    return ConnectionTask.fromSocket(connected, socket.destroy);
  };
  final client = IOClient(inner);
  try {
    return await fetchSubscriptionText(
      uri.toString(),
      client: client,
      timeout: const Duration(seconds: 35),
      followRedirects: false,
      describeNetworkErrors: false,
    ).timeout(const Duration(seconds: 40));
  } finally {
    client.close();
  }
}
