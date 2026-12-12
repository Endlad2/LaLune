import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';

const deployCommand =
    r"""umask 077; p=$(mktemp) || exit 1; trap 'rm -f -- "$p"' EXIT; cat >"$p" && tail -n 1 "$p" | grep -qx '# LALUNE_DEPLOY_EOF' && sh "$p" """;

Future<String> deployPanel(Map<String, dynamic> request) async {
  final host = request['host'] as String;
  final port = request['port'] as int;
  final panelPort = request['panel_port'] as int;
  final image = request['panel_image'] as String;
  final panelUrl = request['panel_url'] as String;
  final publicUri = Uri.tryParse(panelUrl);
  final hostKey = (request['host_key'] as String).trim().split(RegExp(r'\s+'));
  if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9.:-]*$').hasMatch(host) ||
      port < 1 ||
      port > 65535 ||
      panelPort < 1 ||
      panelPort > 65535 ||
      !RegExp(r'^[A-Za-z0-9][A-Za-z0-9_./:@-]*$').hasMatch(image) ||
      (panelUrl.isNotEmpty &&
          (publicUri?.scheme != 'https' ||
              publicUri?.hasAuthority != true ||
              publicUri?.userInfo.isNotEmpty == true ||
              publicUri?.hasQuery == true ||
              publicUri?.hasFragment == true ||
              (publicUri!.path.isNotEmpty && publicUri.path != '/'))) ||
      hostKey.length < 2) {
    throw const FormatException(
      'Проверьте адрес, порт, SSH-ключ хоста и URL панели.',
    );
  }
  final fingerprint =
      'SHA256:${base64.encode(sha256.convert(base64.decode(hostKey[1])).bytes).replaceAll('=', '')}';
  request['host_key'] = hostKey.take(2).join(' ');

  if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
    final executable = File(Platform.resolvedExecutable);
    final folder = executable.parent.path;
    final binary =
        Platform.isMacOS
            ? '$folder/../Resources/lalune-deploy-manager'
            : '$folder${Platform.pathSeparator}lalune-deploy-manager${Platform.isWindows ? '.exe' : ''}';
    if (!File(binary).existsSync()) {
      throw const FileSystemException(
        'DeployManager отсутствует в комплекте LaLune.',
      );
    }
    final process = await Process.start(binary, const []);
    final output = process.stdout.transform(utf8.decoder).join();
    final errors =
        process.stderr
            .transform(const Utf8Decoder(allowMalformed: true))
            .join();
    process.stdin.writeln(jsonEncode(request));
    await process.stdin.close();
    try {
      final code = await process.exitCode.timeout(const Duration(minutes: 8));
      if (code != 0) throw StateError((await errors).trim());
      return (await output).trim();
    } finally {
      process.kill();
    }
  }

  final socket = await SSHSocket.connect(
    host,
    port,
    timeout: const Duration(seconds: 15),
  );
  final password = request['password'] as String?;
  final key = request['private_key'] as String?;
  SSHClient? ssh;
  try {
    ssh = SSHClient(
      socket,
      username: request['user'] as String,
      onPasswordRequest: password == null ? null : () => password,
      identities: key == null ? null : SSHKeyPair.fromPem(key, password),
      onVerifyHostKey: (_, actual) => utf8.decode(actual) == fingerprint,
    );
    final session = await ssh
        .execute(deployCommand)
        .timeout(const Duration(seconds: 30));
    final script = await rootBundle.loadString('auth/deploy_panel.sh');
    String quote(String value) => "'${value.replaceAll("'", "'\\''")}'";
    final payload = '''
panel_port=$panelPort
panel_token=${quote(request['panel_token'] as String)}
panel_image=${quote(image)}
panel_url=${quote(panelUrl)}
$script
# LALUNE_DEPLOY_EOF
''';
    final output =
        session.stdout.cast<List<int>>().transform(utf8.decoder).join();
    final errors =
        session.stderr
            .cast<List<int>>()
            .transform(const Utf8Decoder(allowMalformed: true))
            .join();
    session.stdin.add(Uint8List.fromList(utf8.encode(payload)));
    await session.stdin.close();
    await session.done.timeout(const Duration(minutes: 8));
    if (session.exitCode != 0) throw StateError((await errors).trim());
    return (await output).trim();
  } finally {
    if (ssh == null) {
      await socket.close();
    } else {
      ssh.close();
    }
  }
}
