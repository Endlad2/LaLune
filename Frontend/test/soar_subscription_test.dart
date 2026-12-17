import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lalune/api/soar_subscription.dart';
import 'package:lalune/models/soar_config.dart';
import 'package:lalune/models/subscription.dart';
import 'package:lalune/utils/config_input.dart';

String link(String scheme, Object data, {bool urlSafe = true}) {
  final bytes = utf8.encode(jsonEncode(data));
  return '$scheme://${urlSafe ? base64Url.encode(bytes).replaceAll('=', '') : base64.encode(bytes)}';
}

void main() {
  final config = {
    'zone': 'tunnel.example.test',
    'pubkey': base64.encode(List.filled(32, 0x7f)),
    'resolvers': ['192.0.2.1:53', '[2001:db8::1]:53'],
  };
  final url = 'https://updates.example.test:8445/sub?token=a%2Bb';

  test(
    'DNS subscription QR is recognized; both base64 variants round-trip',
    () {
      for (final urlSafe in [true, false]) {
        final source = link('dns', {
          'config': config,
          'sub_url': url,
        }, urlSafe: urlSafe);
        final input = detectConfigInput('LaLuneSUB: $source');
        expect(input?.isSubscription, isTrue);
        final sub = SoarSubscription.parse(input!.payload);
        expect(sub.url.toString(), url);
        expect(sub.config.toJson(), config);
      }
    },
  );

  test('separate profile format is recognized and accepted as DNS config', () {
    final profile = link('soar', config);
    final input = detectConfigInput(profile);
    expect(input?.protocol, 'Soar');
    expect(input?.isSubscription, isFalse);
    expect(input?.payload, profile);
    final sub = SoarSubscription.parse(
      link('dns', {'config': profile, 'sub_url': url}),
    );
    expect(sub.config.toJson(), config);
  });

  test(
    'SOCKS connection sends the original hostname and GET only through the tunnel',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final checked = Completer<void>();
      final listening = server.listen((socket) async {
        final chunks = StreamIterator<Uint8List>(socket);
        final buffer = <int>[];
        Future<List<int>> read(int count) async {
          while (buffer.length < count) {
            if (!await chunks.moveNext())
              throw StateError('SOCKS client closed early');
            buffer.addAll(chunks.current);
          }
          final result = buffer.sublist(0, count);
          buffer.removeRange(0, count);
          return result;
        }

        try {
          expect(await read(3), [5, 1, 0]);
          socket.add([5, 0]);
          await socket.flush();
          expect(await read(4), [5, 1, 0, 3]);
          final nameLength = (await read(1)).single;
          expect(ascii.decode(await read(nameLength)), 'not-in-dns.invalid');
          expect(await read(2), [0x20, 0xfd]);
          socket.add([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
          await socket.flush();
          final request = <int>[];
          while (request.length < 4096) {
            request.add((await read(1)).single);
            if (ascii.decode(request).endsWith('\r\n\r\n')) break;
          }
          expect(
            ascii.decode(request),
            startsWith('GET /subscription?token=a%2Bb HTTP/1.1'),
          );
          const body = '{"hoster":"from SOCKS"}';
          socket.write(
            'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body',
          );
          await socket.flush();
          checked.complete();
        } catch (error, stack) {
          checked.completeError(error, stack);
        } finally {
          await chunks.cancel();
          socket.destroy();
        }
      });
      addTearDown(listening.cancel);
      final body = await fetchViaSoarSocks(
        Uri.parse('http://not-in-dns.invalid:8445/subscription?token=a%2Bb'),
        server.port,
      );
      expect(jsonDecode(body)['hoster'], 'from SOCKS');
      await checked.future;
    },
  );

  test('malformed DNS sources and nested URLs are rejected before I/O', () {
    for (final source in [
      'dns://!',
      link('dns', {'sub_url': 'file:///etc/hosts', 'config': config}),
      link('dns', {'sub_url': 'dns://abc', 'config': config}),
      link('dns', {
        'sub_url': 'https://user@updates.example.test/',
        'config': config,
      }),
      link('dns', {
        'sub_url': url,
        'config': {...config, 'pubkey': 'bad'},
      }),
      link('dns', {
        'sub_url': url,
        'config': {...config, 'resolvers': []},
      }),
    ]) {
      expect(
        () => SoarSubscription.parse(source),
        throwsA(isA<SubscriptionFormatException>()),
      );
    }
  });
}
