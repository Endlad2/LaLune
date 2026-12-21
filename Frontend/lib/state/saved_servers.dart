// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/server_ssh_install.dart';

const _channel = MethodChannel('com.lalune/native');
bool get supportsSavedServers =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

final savedServersProvider = FutureProvider<List<Map<String, dynamic>>>((
  ref,
) async {
  if (!supportsSavedServers) return [];
  final raw = await _channel.invokeMethod<String>('readSavedServers');
  return (jsonDecode(raw ?? '[]') as List).cast<Map<String, dynamic>>();
});

Future<void> saveInstalledServer(
  Ref ref, {
  required SshServerProtocol protocol,
  required String host,
  required int port,
  required String sshUser,
  required ServerInstallResult result,
  Map<String, String>? sshAccess,
}) async {
  if (!supportsSavedServers) return;
  final servers = [...await ref.read(savedServersProvider.future)];
  final key =
      protocol == SshServerProtocol.panel
          ? '${protocol.name}:$sshUser@$host:$port'
          : '${protocol.name}:$host:$port';
  final index = servers.indexWhere((entry) => entry['key'] == key);
  final server = {
    if (index >= 0) ...servers[index],
    'key': key,
    'protocol': protocol.label,
    'host': host,
    'port': port,
    'sshUser': sshUser,
    if (sshAccess != null) 'sshAccess': sshAccess,
    if (result.panel case final value?) 'panel': value,
    if (result.panelUser case final value?) 'panelUser': value,
    if (result.password case final value?) 'password': value,
    if (result.tunnelPassword case final value?) 'tunnelPassword': value,
  };
  if (index >= 0) {
    servers[index] = server;
  } else {
    servers.add(server);
  }
  if (sshAccess != null) {
    for (var i = 0; i < servers.length; i++) {
      final entry = servers[i];
      if (entry['host'] == host &&
          entry['port'] == port &&
          entry['sshUser'] == sshUser) {
        servers[i] = {...entry, 'sshAccess': sshAccess};
      }
    }
  }
  await _channel.invokeMethod<void>('writeSavedServers', {
    'servers': jsonEncode(servers),
  });
  ref.invalidate(savedServersProvider);
}
