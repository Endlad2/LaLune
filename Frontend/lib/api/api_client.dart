// SPDX-License-Identifier: Apache-2.0
//
// HTTP клиент к бэкенду.
//
// По умолчанию — 127.0.0.1:1062. Но если UI подключён к OpenWRT-роутеру,
// baseUrl переключается на IP роутера (192.168.x.y:1062).
//
// Метод setBaseUrl() меняет адрес для ВСЕХ последующих запросов.
// При подключении к роутеру UI вызывает setBaseUrl(routerIp),
// при отключении — setBaseUrl('127.0.0.1').
//
// Все notifier'ы подписаны на baseUrlChanges и перезагружают данные.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'api_exception.dart';

class ApiClient {
  static const String _defaultHost = '127.0.0.1';
  static const int _defaultPort = 1062;
  static int _localPort = _defaultPort;
  static const Duration _timeout = Duration(seconds: 30);

  /// Port of THIS app's local backend (1062 original, 1064 LaLune Test).
  static int get localPort => _localPort;

  /// Read the package-specific Android backend port before creating providers.
  static Future<void> initializeLocalPort() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      _localPort = await const MethodChannel('com.lalune/native')
              .invokeMethod<int>('getApiPort') ??
          _defaultPort;
    } catch (_) {
      _localPort = _defaultPort;
    }
  }

  final http.Client _http;

  /// Текущий host — изменяется через setBaseUrl.
  String _host = _defaultHost;
  int _port = _localPort;

  /// Слушатели смены baseUrl (notifier'ы перезагружают данные).
  final _baseUrlChanges = StreamController<String>.broadcast();

  ApiClient({http.Client? httpClient}) : _http = httpClient ?? http.Client();

  String get host => _host;
  int get port => _port;
  String get baseUrl => 'http://$_host:$_port';
  bool get isLocalhost => _host == _defaultHost;
  Stream<String> get baseUrlChanges => _baseUrlChanges.stream;

  /// Переключить API на другой хост (или обратно на 127.0.0.1).
  void setBaseUrl(String host, {int? port}) {
    final nextPort = host == _defaultHost ? _localPort : (port ?? _defaultPort);
    if (_host == host && _port == nextPort) return;
    _host = host;
    _port = nextPort;
    _baseUrlChanges.add(baseUrl);
  }

  /// Вернуть API на localhost.
  void resetBaseUrl() => setBaseUrl(_defaultHost);

  Uri _uri(String path, [Map<String, String>? query]) {
    return Uri(
      scheme: 'http',
      host: _host,
      port: _port,
      path: path,
      queryParameters: query,
    );
  }

  Future<Map<String, dynamic>> getJson(String path,
      {Map<String, String>? query}) async {
    try {
      final resp = await _http.get(_uri(path, query)).timeout(_timeout);
      return _decode(resp);
    } on TimeoutException {
      throw ApiException('timeout: $path');
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('$e');
    }
  }

  Future<List<dynamic>> getJsonList(String path,
      {Map<String, String>? query}) async {
    try {
      final resp = await _http.get(_uri(path, query)).timeout(_timeout);
      return _decodeList(resp);
    } on TimeoutException {
      throw ApiException('timeout: $path');
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('$e');
    }
  }

  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body, {
    Duration timeout = _timeout,
    bool localOnly = false,
  }) async {
    try {
      if (!localOnly) {
        final resp = await _http.post(
          _uri(path),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(body),
        ).timeout(timeout);
        return _decode(resp);
      }
      final uri = Uri(scheme: 'http', host: _defaultHost, port: _localPort, path: path);
      final request = http.Request('POST', uri)
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode(body);
      request.followRedirects = false;
      final resp = await _http
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
      return _decode(resp);
    } on TimeoutException {
      throw ApiException('timeout: $path');
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('$e');
    }
  }

  Future<Map<String, dynamic>> putJson(
      String path, Map<String, dynamic> body) async {
    try {
      final resp = await _http
          .put(
            _uri(path),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(_timeout);
      return _decode(resp);
    } on TimeoutException {
      throw ApiException('timeout: $path');
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('$e');
    }
  }

  Future<Map<String, dynamic>> patchJson(
      String path, Map<String, dynamic> body) async {
    try {
      final resp = await _http
          .patch(
            _uri(path),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(_timeout);
      return _decode(resp);
    } on TimeoutException {
      throw ApiException('timeout: $path');
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('$e');
    }
  }

  Future<Map<String, dynamic>> deleteJson(String path) async {
    try {
      final resp = await _http.delete(_uri(path)).timeout(_timeout);
      return _decode(resp);
    } on TimeoutException {
      throw ApiException('timeout: $path');
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('$e');
    }
  }

  Future<bool> ping() async {
    try {
      final resp =
          await _http.get(_uri('/ping')).timeout(const Duration(seconds: 2));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Пинг конкретного хоста (для сканера роутеров).
  /// Возвращает распарсенный /ping или null.
  static Future<Map<String, dynamic>?> pingHost(String host,
      {Duration timeout = const Duration(milliseconds: 800)}) async {
    try {
      final uri = Uri(
        scheme: 'http',
        host: host,
        port: _defaultPort,
        path: '/ping',
      );
      final client = http.Client();
      try {
        final resp = await client.get(uri).timeout(timeout);
        if (resp.statusCode != 200) return null;
        final j = jsonDecode(resp.body) as Map<String, dynamic>;
        return j;
      } finally {
        client.close();
      }
    } catch (_) {
      return null;
    }
  }

  ApiException _responseError(http.Response resp) {
    var message = 'HTTP ${resp.statusCode}';
    final body = resp.body.trim();
    if (body.isNotEmpty) {
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          final value =
              decoded['error'] ?? decoded['message'] ?? decoded['detail'];
          if (value != null && value.toString().trim().isNotEmpty) {
            message = value.toString().trim();
          }
        } else if (decoded is String && decoded.trim().isNotEmpty) {
          message = decoded.trim();
        }
      } catch (_) {
        // Some proxies/older backends return a plain-text error body.
        if (body.length <= 1000) message = body;
      }
    }
    return ApiException(message, statusCode: resp.statusCode);
  }

  Map<String, dynamic> _decode(http.Response resp) {
    if (resp.statusCode >= 400) {
      throw _responseError(resp);
    }
    if (resp.body.isEmpty) return {};
    try {
      return jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (e) {
      throw ApiException('invalid json: $e');
    }
  }

  List<dynamic> _decodeList(http.Response resp) {
    if (resp.statusCode >= 400) {
      throw _responseError(resp);
    }
    if (resp.body.isEmpty) return [];
    try {
      return jsonDecode(resp.body) as List<dynamic>;
    } catch (e) {
      throw ApiException('invalid json: $e');
    }
  }
}
