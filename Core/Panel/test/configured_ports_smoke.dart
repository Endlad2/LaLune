import '../lib/configured_ports.dart';

void expectEqual(String got, String expected) {
  if (got != expected) throw StateError('Expected $expected; got $got');
}
void main() {
  expectEqual(configuredPorts('RoVS', {'url': 'https://example.test:9443', 'port': '12345'}), 'API: 9443 · Клиенты: 12345');
  expectEqual(configuredPorts('CSQTTR', {'url': 'https://example.test', 'port': '65536'}), 'API: 443');
  expectEqual(configuredPorts('ToTS', {'url': 'http://127.0.0.1:9080'}), 'API: 9080');
  expectEqual(configuredPorts('Jorey', {'wss': '192.0.2.1:8443', 'https': '[2001:db8::1]:9443'}), 'WSS: 8443 · HTTPS: 9443');
  expectEqual(configuredPorts('RoVS', {'url': 'bad', 'port': '0'}), '');
  print('Configured endpoint ports: 5 cases passed');
}
